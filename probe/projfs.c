/*
 * drop!: minimal ProjFS provider (the mechanism VFS for Git uses): it
 * projects the files of a source directory into a virtualization root.
 * Not part of Git.
 *
 * usage: projfs SOURCE ROOT SECONDS
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <objbase.h>
#include <projectedfslib.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

#pragma comment(lib, "ProjectedFSLib.lib")
#pragma comment(lib, "ole32.lib")

#define MAXE 256
#define MAXS 64

struct entry {
	wchar_t name[MAX_PATH];
	PRJ_FILE_BASIC_INFO info;
};

struct session {
	int used, n, idx, have_expr;
	GUID id;
	wchar_t expr[MAX_PATH];
	struct entry e[MAXE];
};

static wchar_t source[MAX_PATH];
static struct session *sessions;
static CRITICAL_SECTION cs;

static void src_path(wchar_t *out, PCWSTR rel)
{
	if (rel && *rel)
		swprintf(out, MAX_PATH * 2, L"%ls\\%ls", source, rel);
	else
		swprintf(out, MAX_PATH * 2, L"%ls", source);
}

static int basic_info(const wchar_t *path, PRJ_FILE_BASIC_INFO *info)
{
	HANDLE h = CreateFileW(path, FILE_READ_ATTRIBUTES, FILE_SHARE_READ |
			       FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
			       OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
	FILE_BASIC_INFO b;
	FILE_STANDARD_INFO s;
	int ok;

	if (h == INVALID_HANDLE_VALUE)
		return 0;
	ok = GetFileInformationByHandleEx(h, FileBasicInfo, &b, sizeof(b)) &&
	     GetFileInformationByHandleEx(h, FileStandardInfo, &s, sizeof(s));
	CloseHandle(h);
	if (!ok)
		return 0;
	memset(info, 0, sizeof(*info));
	info->IsDirectory = s.Directory;
	info->FileSize = s.Directory ? 0 : s.EndOfFile.QuadPart;
	info->CreationTime = b.CreationTime;
	info->LastAccessTime = b.LastAccessTime;
	info->LastWriteTime = b.LastWriteTime;
	info->ChangeTime = b.ChangeTime;
	info->FileAttributes = b.FileAttributes;
	return 1;
}

static int cmp_entry(const void *a, const void *b)
{
	return PrjFileNameCompare(((const struct entry *)a)->name,
				  ((const struct entry *)b)->name);
}

static struct session *find_session(const GUID *id)
{
	int i;

	for (i = 0; i < MAXS; i++)
		if (sessions[i].used && IsEqualGUID(&sessions[i].id, id))
			return &sessions[i];
	return NULL;
}

static HRESULT CALLBACK start_enum(const PRJ_CALLBACK_DATA *d, const GUID *id)
{
	wchar_t dir[MAX_PATH * 2], pattern[MAX_PATH * 2], full[MAX_PATH * 2];
	WIN32_FIND_DATAW fd;
	struct session *s = NULL;
	HANDLE h;
	int i;

	EnterCriticalSection(&cs);
	for (i = 0; i < MAXS && !s; i++)
		if (!sessions[i].used)
			s = &sessions[i];
	if (!s) {
		LeaveCriticalSection(&cs);
		return E_OUTOFMEMORY;
	}
	memset(s, 0, sizeof(*s));
	s->used = 1;
	s->id = *id;
	src_path(dir, d->FilePathName);
	swprintf(pattern, MAX_PATH * 2, L"%ls\\*", dir);
	h = FindFirstFileW(pattern, &fd);
	if (h != INVALID_HANDLE_VALUE) {
		do {
			if (!wcscmp(fd.cFileName, L".") ||
			    !wcscmp(fd.cFileName, L"..") || s->n >= MAXE)
				continue;
			swprintf(full, MAX_PATH * 2, L"%ls\\%ls", dir,
				 fd.cFileName);
			if (!basic_info(full, &s->e[s->n].info))
				continue;
			wcsncpy(s->e[s->n].name, fd.cFileName, MAX_PATH - 1);
			s->n++;
		} while (FindNextFileW(h, &fd));
		FindClose(h);
	}
	qsort(s->e, s->n, sizeof(s->e[0]), cmp_entry);
	LeaveCriticalSection(&cs);
	return S_OK;
}

static HRESULT CALLBACK end_enum(const PRJ_CALLBACK_DATA *d, const GUID *id)
{
	struct session *s;

	EnterCriticalSection(&cs);
	s = find_session(id);
	if (s)
		s->used = 0;
	LeaveCriticalSection(&cs);
	return S_OK;
}

static HRESULT CALLBACK get_enum(const PRJ_CALLBACK_DATA *d, const GUID *id,
				 PCWSTR expr, PRJ_DIR_ENTRY_BUFFER_HANDLE buf)
{
	struct session *s;
	HRESULT hr = S_OK;

	EnterCriticalSection(&cs);
	s = find_session(id);
	if (!s) {
		LeaveCriticalSection(&cs);
		return E_INVALIDARG;
	}
	if (!s->have_expr || (d->Flags & PRJ_CB_DATA_FLAG_ENUM_RESTART_SCAN)) {
		s->idx = 0;
		s->have_expr = 1;
		wcsncpy(s->expr, expr ? expr : L"", MAX_PATH - 1);
		s->expr[MAX_PATH - 1] = 0;
	}
	for (; s->idx < s->n; s->idx++) {
		if (s->expr[0] &&
		    !PrjFileNameMatch(s->e[s->idx].name, s->expr))
			continue;
		hr = PrjFillDirEntryBuffer(s->e[s->idx].name,
					   &s->e[s->idx].info, buf);
		if (FAILED(hr))
			break;
	}
	LeaveCriticalSection(&cs);
	/* a full buffer is not an error: the rest comes with the next call */
	return hr == HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER) ? S_OK : hr;
}

static HRESULT CALLBACK get_info(const PRJ_CALLBACK_DATA *d)
{
	wchar_t path[MAX_PATH * 2];
	PRJ_PLACEHOLDER_INFO info;

	src_path(path, d->FilePathName);
	memset(&info, 0, sizeof(info));
	if (!basic_info(path, &info.FileBasicInfo))
		return HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND);
	printf("placeholder: %ls\n", d->FilePathName);
	fflush(stdout);
	return PrjWritePlaceholderInfo(d->NamespaceVirtualizationContext,
				       d->FilePathName, &info, sizeof(info));
}

static HRESULT CALLBACK get_data(const PRJ_CALLBACK_DATA *d, UINT64 offset,
				 UINT32 length)
{
	wchar_t path[MAX_PATH * 2];
	OVERLAPPED ov;
	HRESULT hr;
	HANDLE h;
	DWORD got = 0;
	void *buf;

	src_path(path, d->FilePathName);
	h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ |
			FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
			OPEN_EXISTING, 0, NULL);
	if (h == INVALID_HANDLE_VALUE)
		return HRESULT_FROM_WIN32(GetLastError());
	buf = PrjAllocateAlignedBuffer(d->NamespaceVirtualizationContext,
				       length);
	if (!buf) {
		CloseHandle(h);
		return E_OUTOFMEMORY;
	}
	memset(&ov, 0, sizeof(ov));
	ov.Offset = (DWORD)offset;
	ov.OffsetHigh = (DWORD)(offset >> 32);
	if (!ReadFile(h, buf, length, &got, &ov))
		hr = HRESULT_FROM_WIN32(GetLastError());
	else
		hr = PrjWriteFileData(d->NamespaceVirtualizationContext,
				      &d->DataStreamId, buf, offset, got);
	printf("hydrated: %ls (%lu bytes)\n", d->FilePathName,
	       (unsigned long)got);
	fflush(stdout);
	PrjFreeAlignedBuffer(buf);
	CloseHandle(h);
	return hr;
}

int wmain(int argc, wchar_t **argv)
{
	PRJ_NAMESPACE_VIRTUALIZATION_CONTEXT ctx;
	PRJ_CALLBACKS cb;
	HRESULT hr;
	GUID guid;

	if (argc != 4) {
		fprintf(stderr, "usage: projfs SOURCE ROOT SECONDS\n");
		return 2;
	}
	wcsncpy(source, argv[1], MAX_PATH - 1);
	sessions = calloc(MAXS, sizeof(*sessions));
	if (!sessions)
		return 1;
	InitializeCriticalSection(&cs);
	CoCreateGuid(&guid);
	hr = PrjMarkDirectoryAsPlaceholder(argv[2], NULL, NULL, &guid);
	if (FAILED(hr)) {
		printf("PrjMarkDirectoryAsPlaceholder: 0x%08lx\n",
		       (unsigned long)hr);
		return 1;
	}
	memset(&cb, 0, sizeof(cb));
	cb.StartDirectoryEnumerationCallback = start_enum;
	cb.EndDirectoryEnumerationCallback = end_enum;
	cb.GetDirectoryEnumerationCallback = get_enum;
	cb.GetPlaceholderInfoCallback = get_info;
	cb.GetFileDataCallback = get_data;
	hr = PrjStartVirtualizing(argv[2], &cb, NULL, NULL, &ctx);
	if (FAILED(hr)) {
		printf("PrjStartVirtualizing: 0x%08lx\n", (unsigned long)hr);
		return 1;
	}
	printf("READY\n");
	fflush(stdout);
	Sleep(1000 * (DWORD)_wtoi(argv[3]));
	PrjStopVirtualizing(ctx);
	return 0;
}
