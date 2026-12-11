/*
 * Second lstat()/fstat() parity probe for git-for-windows/git#3707: cases
 * the first probe did not cover (ACLs, device names, path forms). Not part
 * of Git.
 *
 * Git for Windows fills `struct stat` from three sources:
 *   dir   NtQueryDirectoryFile(FileFullDirectoryInformation)  (FSCache)
 *   path  GetFileAttributesExW()                               (mingw_lstat)
 *   hnd   GetFileInformationByHandle()                         (mingw_stat/fstat)
 * Candidates exposing ChangeTime:
 *   nt    RtlDosPathNameToNtPathName_U_WithStatus + NtQueryFullAttributesFile
 *   ntrel RtlDosPathNameToRelativeNtPathName_U_WithStatus + same
 *   hex   GetFileInformationByHandleEx(FileBasicInfo + FileStandardInfo)
 *
 * Usage: probe-3707 parity <dir>
 *        probe-3707 scenario <dir>
 *        probe-3707 perf <dir>
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

typedef LONG NTSTATUS;
#define NT_SUCCESS(s) ((NTSTATUS)(s) >= 0)

typedef struct {
	USHORT Length, MaximumLength;
	PWSTR Buffer;
} USTR;

typedef struct {
	ULONG Length;
	HANDLE RootDirectory;
	USTR *ObjectName;
	ULONG Attributes;
	PVOID SecurityDescriptor;
	PVOID SecurityQualityOfService;
} OBJATTR;

typedef struct {
	LARGE_INTEGER CreationTime, LastAccessTime, LastWriteTime, ChangeTime;
	LARGE_INTEGER AllocationSize, EndOfFile;
	ULONG FileAttributes;
} NETOPEN;

typedef struct {
	USTR RelativeName;
	HANDLE ContainingDirectory;
	PVOID CurDirRef;
} RELNAME;

typedef struct {
	union { NTSTATUS Status; PVOID Pointer; } u;
	ULONG_PTR Information;
} IOSB;

typedef struct {
	ULONG NextEntryOffset, FileIndex;
	LARGE_INTEGER CreationTime, LastAccessTime, LastWriteTime, ChangeTime;
	LARGE_INTEGER EndOfFile, AllocationSize;
	ULONG FileAttributes, FileNameLength, EaSize;
	WCHAR FileName[1];
} FULLDIR;

#define P_OBJ_CASE_INSENSITIVE 0x40
#define P_FileFullDirectoryInformation 2
#define P_FileNetworkOpenInformation 34
#define P_STATUS_NO_MORE_FILES ((NTSTATUS)0x80000006L)

static NTSTATUS (NTAPI *pNtQueryFullAttributesFile)(OBJATTR *, NETOPEN *);
static NTSTATUS (NTAPI *pRtlDosPathNameToNtPathName_U_WithStatus)(PCWSTR,
		USTR *, PWSTR *, RELNAME *);
static NTSTATUS (NTAPI *pRtlDosPathNameToRelativeNtPathName_U_WithStatus)(
		PCWSTR, USTR *, PWSTR *, RELNAME *);
static VOID (NTAPI *pRtlReleaseRelativeName)(RELNAME *);
static VOID (NTAPI *pRtlFreeUnicodeString)(USTR *);
static ULONG (NTAPI *pRtlNtStatusToDosError)(NTSTATUS);
static NTSTATUS (NTAPI *pNtQueryDirectoryFile)(HANDLE, HANDLE, PVOID, PVOID,
		IOSB *, PVOID, ULONG, ULONG, BOOLEAN, USTR *, BOOLEAN);
static NTSTATUS (NTAPI *pNtQueryInformationFile)(HANDLE, IOSB *, PVOID,
		ULONG, ULONG);

static void load(void)
{
	HMODULE h = GetModuleHandleW(L"ntdll.dll");
#define L(f) do { FARPROC fp = GetProcAddress(h, #f); \
		if (!fp) { printf("FATAL missing %s\n", #f); exit(2); } \
		memcpy(&p##f, &fp, sizeof(fp)); } while (0)
	L(NtQueryFullAttributesFile);
	L(RtlDosPathNameToNtPathName_U_WithStatus);
	L(RtlDosPathNameToRelativeNtPathName_U_WithStatus);
	L(RtlReleaseRelativeName);
	L(RtlFreeUnicodeString);
	L(RtlNtStatusToDosError);
	L(NtQueryDirectoryFile);
	L(NtQueryInformationFile);
#undef L
}

/* Result of one query, normalized for comparison. */
struct res {
	int ok;
	DWORD err;		/* Win32 error if !ok */
	NTSTATUS st;		/* NTSTATUS if available */
	DWORD attr;
	LONGLONG ctime, atime, wtime, chtime, size;
	int has_ch;
};

static void q_gfaex(const wchar_t *p, struct res *r)
{
	WIN32_FILE_ATTRIBUTE_DATA d;

	memset(r, 0, sizeof(*r));
	if (!GetFileAttributesExW(p, GetFileExInfoStandard, &d)) {
		r->err = GetLastError();
		return;
	}
	r->ok = 1;
	r->attr = d.dwFileAttributes;
	r->ctime = ((LONGLONG)d.ftCreationTime.dwHighDateTime << 32) |
		d.ftCreationTime.dwLowDateTime;
	r->atime = ((LONGLONG)d.ftLastAccessTime.dwHighDateTime << 32) |
		d.ftLastAccessTime.dwLowDateTime;
	r->wtime = ((LONGLONG)d.ftLastWriteTime.dwHighDateTime << 32) |
		d.ftLastWriteTime.dwLowDateTime;
	r->size = ((LONGLONG)d.nFileSizeHigh << 32) | d.nFileSizeLow;
}

static void from_netopen(const NETOPEN *n, struct res *r)
{
	r->ok = 1;
	r->attr = n->FileAttributes;
	r->ctime = n->CreationTime.QuadPart;
	r->atime = n->LastAccessTime.QuadPart;
	r->wtime = n->LastWriteTime.QuadPart;
	r->chtime = n->ChangeTime.QuadPart;
	r->size = n->EndOfFile.QuadPart;
	r->has_ch = 1;
}

static void q_nt(const wchar_t *p, struct res *r)
{
	USTR name;
	OBJATTR oa;
	NETOPEN n;
	NTSTATUS st;

	memset(r, 0, sizeof(*r));
	st = pRtlDosPathNameToNtPathName_U_WithStatus(p, &name, NULL, NULL);
	if (!NT_SUCCESS(st)) {
		/* like GetFileAttributesExW() */
		r->st = st;
		r->err = ERROR_PATH_NOT_FOUND;
		return;
	}
	memset(&oa, 0, sizeof(oa));
	oa.Length = sizeof(oa);
	oa.ObjectName = &name;
	oa.Attributes = P_OBJ_CASE_INSENSITIVE;
	st = pNtQueryFullAttributesFile(&oa, &n);
	pRtlFreeUnicodeString(&name);
	if (!NT_SUCCESS(st))
		goto fail;
	from_netopen(&n, r);
	return;
fail:
	r->st = st;
	r->err = pRtlNtStatusToDosError(st);
}

static void q_ntrel(const wchar_t *p, struct res *r)
{
	USTR name;
	RELNAME rel;
	OBJATTR oa;
	NETOPEN n;
	NTSTATUS st;

	memset(r, 0, sizeof(*r));
	st = pRtlDosPathNameToRelativeNtPathName_U_WithStatus(p, &name, NULL,
							      &rel);
	if (!NT_SUCCESS(st)) {
		/* like GetFileAttributesExW() */
		r->st = st;
		r->err = ERROR_PATH_NOT_FOUND;
		return;
	}
	memset(&oa, 0, sizeof(oa));
	oa.Length = sizeof(oa);
	oa.Attributes = P_OBJ_CASE_INSENSITIVE;
	if (rel.RelativeName.Length) {
		oa.ObjectName = &rel.RelativeName;
		oa.RootDirectory = rel.ContainingDirectory;
	} else {
		oa.ObjectName = &name;
	}
	st = pNtQueryFullAttributesFile(&oa, &n);
	pRtlReleaseRelativeName(&rel);
	pRtlFreeUnicodeString(&name);
	if (!NT_SUCCESS(st))
		goto fail;
	from_netopen(&n, r);
	return;
fail:
	r->st = st;
	r->err = pRtlNtStatusToDosError(st);
}

static HANDLE open_attr(const wchar_t *p)
{
	return CreateFileW(p, FILE_READ_ATTRIBUTES,
			   FILE_SHARE_READ | FILE_SHARE_WRITE |
			   FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
			   FILE_FLAG_BACKUP_SEMANTICS, NULL);
}

static int h_old(HANDLE h, struct res *r)
{
	BY_HANDLE_FILE_INFORMATION d;

	memset(r, 0, sizeof(*r));
	if (!GetFileInformationByHandle(h, &d)) {
		r->err = GetLastError();
		return -1;
	}
	r->ok = 1;
	r->attr = d.dwFileAttributes;
	r->ctime = ((LONGLONG)d.ftCreationTime.dwHighDateTime << 32) |
		d.ftCreationTime.dwLowDateTime;
	r->wtime = ((LONGLONG)d.ftLastWriteTime.dwHighDateTime << 32) |
		d.ftLastWriteTime.dwLowDateTime;
	r->size = ((LONGLONG)d.nFileSizeHigh << 32) | d.nFileSizeLow;
	return 0;
}

static int h_ex(HANDLE h, struct res *r)
{
	FILE_BASIC_INFO b;
	FILE_STANDARD_INFO s;

	memset(r, 0, sizeof(*r));
	if (!GetFileInformationByHandleEx(h, FileBasicInfo, &b, sizeof(b)) ||
	    !GetFileInformationByHandleEx(h, FileStandardInfo, &s, sizeof(s))) {
		r->err = GetLastError();
		return -1;
	}
	r->ok = 1;
	r->attr = b.FileAttributes;
	r->ctime = b.CreationTime.QuadPart;
	r->atime = b.LastAccessTime.QuadPart;
	r->wtime = b.LastWriteTime.QuadPart;
	r->chtime = b.ChangeTime.QuadPart;
	r->size = s.EndOfFile.QuadPart;
	r->has_ch = 1;
	return 0;
}

static int h_nt(HANDLE h, struct res *r)
{
	NETOPEN n;
	IOSB io;
	NTSTATUS st;

	memset(r, 0, sizeof(*r));
	st = pNtQueryInformationFile(h, &io, &n, sizeof(n),
				     P_FileNetworkOpenInformation);
	if (!NT_SUCCESS(st)) {
		r->st = st;
		r->err = pRtlNtStatusToDosError(st);
		return -1;
	}
	from_netopen(&n, r);
	return 0;
}

static void q_hex(const wchar_t *p, struct res *r)
{
	HANDLE h = open_attr(p);

	if (h == INVALID_HANDLE_VALUE) {
		memset(r, 0, sizeof(*r));
		r->err = GetLastError();
		return;
	}
	h_ex(h, r);
	CloseHandle(h);
}

/* Look up `name` in directory `dir` the way the FSCache does. */
static void q_dir(const wchar_t *dir, const wchar_t *name, struct res *r)
{
	static LONGLONG buf[64 * 1024 / sizeof(LONGLONG)];
	IOSB io;
	NTSTATUS st;
	HANDLE h;
	BOOLEAN restart = TRUE;
	size_t nlen = wcslen(name);

	memset(r, 0, sizeof(*r));
	h = CreateFileW(dir, FILE_LIST_DIRECTORY,
			FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
			NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
	if (h == INVALID_HANDLE_VALUE) {
		r->err = GetLastError();
		return;
	}
	for (;;) {
		FULLDIR *e;

		st = pNtQueryDirectoryFile(h, NULL, NULL, NULL, &io, buf,
					   sizeof(buf),
					   P_FileFullDirectoryInformation,
					   FALSE, NULL, restart);
		restart = FALSE;
		if (!NT_SUCCESS(st))
			break;
		e = (FULLDIR *)buf;
		for (;;) {
			if (e->FileNameLength / sizeof(WCHAR) == nlen &&
			    !_wcsnicmp(e->FileName, name, nlen)) {
				r->ok = 1;
				r->attr = e->FileAttributes;
				r->ctime = e->CreationTime.QuadPart;
				r->atime = e->LastAccessTime.QuadPart;
				r->wtime = e->LastWriteTime.QuadPart;
				r->chtime = e->ChangeTime.QuadPart;
				r->size = e->EndOfFile.QuadPart;
				r->has_ch = 1;
				CloseHandle(h);
				return;
			}
			if (!e->NextEntryOffset)
				break;
			e = (FULLDIR *)((BYTE *)e + e->NextEntryOffset);
		}
	}
	CloseHandle(h);
	r->st = st;
	r->err = st == P_STATUS_NO_MORE_FILES ? ERROR_FILE_NOT_FOUND :
		pRtlNtStatusToDosError(st);
}

static void print_res(const char *tag, const struct res *r)
{
	if (!r->ok)
		printf("    %-5s ERR err=%lu st=0x%08lx\n", tag,
		       (unsigned long)r->err, (unsigned long)r->st);
	else
		printf("    %-5s OK  attr=0x%05lx C=%lld A=%lld W=%lld Ch=%lld size=%lld\n",
		       tag, (unsigned long)r->attr, r->ctime, r->atime,
		       r->wtime, r->chtime, r->size);
}

/* Compare what mingw_lstat() uses: success, error, attr, times, size. */
static int same_as_gfaex(const struct res *a, const struct res *b)
{
	if (a->ok != b->ok)
		return 0;
	if (!a->ok)
		return a->err == b->err;
	return a->attr == b->attr && a->ctime == b->ctime &&
		a->atime == b->atime && a->wtime == b->wtime &&
		a->size == b->size;
}


/* ---------------------------------------------------------------- parity */

static int cases, diffs;

static void parity_one(const wchar_t *p)
{
	struct res g, n;
	int same;

	q_gfaex(p, &g);
	q_nt(p, &n);
	same = same_as_gfaex(&g, &n);
	cases++;
	if (!same)
		diffs++;
	printf("  [%s] '%ls'\n", same ? "SAME" : "DIFF", p);
	print_res("gfaex", &g);
	print_res("nt", &n);
}

/* What mingw_stat() and mingw_fstat() see: old vs new handle queries. */
static void handle_one(const wchar_t *p, DWORD access)
{
	struct res o, x;
	HANDLE h = CreateFileW(p, access, FILE_SHARE_READ | FILE_SHARE_WRITE |
			       FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
			       FILE_FLAG_BACKUP_SEMANTICS, NULL);
	int same;

	cases++;
	if (h == INVALID_HANDLE_VALUE) {
		printf("  [OPEN] '%ls' access=0x%lx: err=%lu (both would fail)\n",
		       p, (unsigned long)access, (unsigned long)GetLastError());
		return;
	}
	h_old(h, &o);
	h_ex(h, &x);
	CloseHandle(h);
	/* h_old() leaves atime out; compare what both fill */
	same = o.ok == x.ok && (o.ok ? o.attr == x.attr &&
				o.ctime == x.ctime && o.wtime == x.wtime &&
				o.size == x.size : o.err == x.err);
	if (!same)
		diffs++;
	printf("  [%s] handle '%ls' access=0x%lx\n", same ? "SAME" : "DIFF",
	       p, (unsigned long)access);
	print_res("old", &o);
	print_res("ex", &x);
}

static void write_file(const wchar_t *p, const char *s)
{
	HANDLE h = CreateFileW(p, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS,
			       FILE_ATTRIBUTE_NORMAL, NULL);
	DWORD n;

	if (h == INVALID_HANDLE_VALUE) {
		printf("FATAL create '%ls' err=%lu\n", p,
		       (unsigned long)GetLastError());
		exit(2);
	}
	WriteFile(h, s, (DWORD)strlen(s), &n, NULL);
	CloseHandle(h);
}

static void run(const wchar_t *cmd)
{
	int rc = _wsystem(cmd);

	printf("  $ %ls -> %d\n", cmd, rc);
}

static int cmd_parity2(const wchar_t *base)
{
	wchar_t abs[MAX_PATH], dir[MAX_PATH], buf[2 * MAX_PATH];
	wchar_t shortp[MAX_PATH];
	HANDLE w;
	DWORD n;

	if (!SetCurrentDirectoryW(base)) {
		printf("FATAL chdir err=%lu\n", (unsigned long)GetLastError());
		return 2;
	}
	CreateDirectoryW(L"pt", NULL);
	CreateDirectoryW(L"pt\\sub", NULL);
	CreateDirectoryW(L"pt\\dlist", NULL);
	CreateDirectoryW(L"pt\\dlist2", NULL);
	CreateDirectoryW(L"pt\\dall", NULL);
	write_file(L"pt\\file.txt", "AAAA");
	write_file(L"pt\\sub\\inner.txt", "BBBB");
	write_file(L"pt\\deny_ra.txt", "CCCC");
	write_file(L"pt\\deny_f.txt", "DDDD");
	write_file(L"pt\\noace.txt", "EEEE");
	write_file(L"pt\\dlist\\inner.txt", "FFFF");
	write_file(L"pt\\dlist2\\inner.txt", "GGGG");
	write_file(L"pt\\dall\\inner.txt", "HHHH");
	write_file(L"pt\\hsr.txt", "IIII");
	write_file(L"pt\\comp.txt", "JJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJ");
	write_file(L"pt\\long file name with spaces.txt", "KKKK");
	SetFileAttributesW(L"pt\\hsr.txt", FILE_ATTRIBUTE_HIDDEN |
			   FILE_ATTRIBUTE_SYSTEM | FILE_ATTRIBUTE_READONLY);
	printf("symlink dir: %d\n", CreateSymbolicLinkW(L"pt\\lnk_dir",
	       L"sub", SYMBOLIC_LINK_FLAG_DIRECTORY |
	       SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE));
	run(L"mklink /J pt\\junction pt\\sub >NUL");
	run(L"compact /c pt\\comp.txt >NUL");
	run(L"icacls pt\\deny_ra.txt /deny \"%USERNAME%\":(RA) >NUL");
	run(L"icacls pt\\deny_f.txt /deny \"%USERNAME%\":F >NUL");
	run(L"icacls pt\\noace.txt /inheritance:r >NUL");
	run(L"icacls pt\\dlist /deny \"%USERNAME%\":(RD) >NUL");
	run(L"icacls pt\\dlist2\\inner.txt /deny \"%USERNAME%\":(RA) >NUL");
	run(L"icacls pt\\dlist2 /deny \"%USERNAME%\":(RD) >NUL");
	run(L"icacls pt\\dall /deny \"%USERNAME%\":F >NUL");

	/* a file being written through another handle */
	w = CreateFileW(L"pt\\writing.txt", GENERIC_WRITE, FILE_SHARE_READ |
			FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
			CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
	if (w != INVALID_HANDLE_VALUE)
		WriteFile(w, "LLLLLLLL", 8, &n, NULL);

	GetFullPathNameW(L"pt\\file.txt", MAX_PATH, abs, NULL);
	GetFullPathNameW(L"pt", MAX_PATH, dir, NULL);

	printf("ACLs\n");
	parity_one(L"pt\\deny_ra.txt");
	parity_one(L"pt\\deny_f.txt");
	parity_one(L"pt\\noace.txt");
	parity_one(L"pt\\dlist");
	parity_one(L"pt\\dlist\\inner.txt");
	parity_one(L"pt\\dlist2\\inner.txt");
	parity_one(L"pt\\dall");
	parity_one(L"pt\\dall\\inner.txt");

	printf("attributes and contents\n");
	parity_one(L"pt\\hsr.txt");
	parity_one(L"pt\\comp.txt");
	parity_one(L"pt\\writing.txt");

	printf("device names\n");
	parity_one(L"CON");
	parity_one(L"COM1");
	parity_one(L"AUX");
	parity_one(L"PRN");
	parity_one(L"CONIN$");
	parity_one(L"pt\\CON");
	parity_one(L"pt\\con.txt");
	parity_one(L"pt\\nul.txt");
	parity_one(L"pt\\COM1.txt");

	printf("path forms\n");
	parity_one(L"");
	parity_one(L"pt\\file.txt::$DATA");
	parity_one(L"pt\\file.txt:missing");
	parity_one(L"pt\\sub\\");
	parity_one(L"pt\\file.txt\\");
	parity_one(L"pt\\\\file.txt");
	parity_one(L".\\pt\\file.txt");
	parity_one(L"pt\\..\\pt\\file.txt");
	parity_one(L"pt\\lnk_dir\\inner.txt");
	parity_one(L"pt\\junction\\inner.txt");
	swprintf(buf, ARRAYSIZE(buf), L"%lc:pt\\file.txt", abs[0]);
	parity_one(buf);
	swprintf(buf, ARRAYSIZE(buf), L"%lc:", abs[0]);
	parity_one(buf);
	parity_one(L"C:");
	swprintf(buf, ARRAYSIZE(buf), L"\\\\.\\%ls", abs);
	parity_one(buf);
	swprintf(buf, ARRAYSIZE(buf), L"\\\\?\\%ls\\", dir);
	parity_one(buf);
	swprintf(buf, ARRAYSIZE(buf), L"%ls\\..\\pt\\.\\file.txt", dir);
	parity_one(buf);
	n = GetShortPathNameW(L"pt\\long file name with spaces.txt", shortp,
			      ARRAYSIZE(shortp));
	printf("  short name: '%ls' (%lu)\n", n ? shortp : L"(none)",
	       (unsigned long)n);
	if (n && wcscmp(shortp, L"pt\\long file name with spaces.txt"))
		parity_one(shortp);
	parity_one(L"pt\\long file name with spaces.txt");

	printf("handles (mingw_stat() opens with access 0, fstat() gets what"
	       " Git opened)\n");
	handle_one(L"pt\\file.txt", 0);
	handle_one(L"pt\\file.txt", GENERIC_READ);
	handle_one(L"pt\\sub", 0);
	handle_one(L"pt\\lnk_dir", 0);
	handle_one(L"pt\\junction", 0);
	handle_one(L"pt\\hsr.txt", 0);
	handle_one(L"pt\\comp.txt", 0);
	handle_one(L"pt\\writing.txt", 0);
	handle_one(L"pt\\deny_ra.txt", 0);
	handle_one(L"pt\\noace.txt", 0);
	handle_one(L"pt\\dlist\\inner.txt", 0);

	if (w != INVALID_HANDLE_VALUE)
		CloseHandle(w);
	printf("parity2: %d cases, %d differences\n", cases, diffs);
	return diffs ? 1 : 0;
}

int wmain(int argc, wchar_t **argv)
{
	load();
	if (argc == 3 && !wcscmp(argv[1], L"parity2"))
		return cmd_parity2(argv[2]);
	printf("usage: parity2 parity2 <dir>\n");
	return 2;
}
