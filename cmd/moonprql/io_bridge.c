/*
 * Cross-platform zero-dependency C-IO bridge for MoonPRQL native CLI.
 *
 * Security & portability invariants:
 * - Windows:
 *   * Lossless wide CLI arguments via GetCommandLineW + CommandLineToArgvW
 *     (loaded from System32 shell32.dll so both MSVC and MinGW/Clang work),
 *     strict UTF-16 -> UTF-8 (WC_ERR_INVALID_CHARS).
 *   * All three standard streams switched to _O_BINARY with return-value checks.
 *   * Full path normalization via GetFullPathNameW (supports drive-relative paths
 *     such as D:out.sql, UNC paths, and long paths), short basename-independent
 *     temp names, parent directory handle pinning, mandatory GetVolumeInformationByHandleW
 *     check (query failure aborts before temp creation), restricted owner-only
 *     SE_DACL_PROTECTED temp creation, mandatory DACL + attribute preservation
 *     on FILE_PERSISTENT_ACLS volumes via System32 advapi32.dll, strict
 *     FlushFileBuffers (no ignored errors), bounded version-token verification
 *     (token generation checks meta_size == read_len; verify checks metadata first
 *     with 0 bytes read on mismatch and enforces an independent hard cap of
 *     MP_MAX_VERIFY_BYTES), atomic non-overwriting creation for brand-new files
 *     (Flags = 0 / MoveFileExW(..., 0) -> Conflict on ERROR_ALREADY_EXISTS), and
 *     for existing files h_orig held with FILE_SHARE_READ only throughout
 *     verify/write/DACL/flush followed by FileRenameInfoEx (POSIX semantics) or
 *     re-verified MoveFileExW fallback (re-opening leaf with FILE_FLAG_OPEN_REPARSE_POINT
 *     + FILE_SHARE_READ to re-verify identity & version right before MoveFileExW).
 * - POSIX (Linux / macOS):
 *   * Exact raw argv bytes via moonbit_rt_get_cli_args(), strictly decoded in MoonBit.
 *   * SIGPIPE ignored via sigaction so broken pipes surface as write errors.
 *   * Direct-device writes open with O_WRONLY | O_NONBLOCK | O_CLOEXEC and verify
 *     fstat(fd) is non-regular, non-directory, and matches the classified (st_dev, st_ino)
 *     before writing a single byte.
 *   * Parent directory FD pinning (open(O_DIRECTORY) + openat(O_NOFOLLOW) +
 *     fstatat(AT_SYMLINK_NOFOLLOW) + renameat2/renameatx_np/linkat/renameat + unlinkat),
 *     restricted 0600 temp creation with zero inherited-ACL exposure (on Linux,
 *     openat(..., 0600) masks ACL_MASK to 000 and fremovexattr strips inherited
 *     access ACL before writing byte 0; on macOS extended-security volumes,
 *     openx_np with FILESEC_MODE=0600 + FILESEC_ACL(ACL_FLAG_NO_INHERIT) blocks
 *     parent ACL inheritance atomically at inode creation time), mandatory ownership
 *     (fchown) + exact ACL/mode restoration (Linux fsetxattr directly from 0600;
 *     macOS fchmodx_np atomically applying target/derived ACL or _FILESEC_REMOVE_ACL
 *     with final mode), strict fsync (no ignored EINVAL/ENOTSUP/EROFS), atomic
 *     non-overwriting creation for brand-new files (Linux renameat2(RENAME_NOREPLACE)
 *     / macOS renameatx_np(RENAME_EXCL) with linkat(2) fallback -> EEXIST maps to
 *     Conflict), and bounded version-token verification followed immediately by
 *     pre-renameat fstatat(AT_SYMLINK_NOFOLLOW).
 */

#if !defined(_WIN32)
#if defined(__APPLE__)
#if !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE
#endif
#else
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#if !defined(_XOPEN_SOURCE)
#define _XOPEN_SOURCE 700
#endif
#if !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif
#endif
#endif

#if defined(_WIN32)
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#endif

#include <moonbit.h>
#include <errno.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <aclapi.h>
#include <fcntl.h>
#include <io.h>
#include <windows.h>
#ifndef WC_ERR_INVALID_CHARS
#define WC_ERR_INVALID_CHARS 0x00000080
#endif
#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif
#ifndef FILE_RENAME_FLAG_REPLACE_IF_EXISTS
#define FILE_RENAME_FLAG_REPLACE_IF_EXISTS 0x00000001u
#endif
#ifndef FILE_RENAME_FLAG_POSIX_SEMANTICS
#define FILE_RENAME_FLAG_POSIX_SEMANTICS 0x00000002u
#endif
#ifndef SE_DACL_PROTECTED
#define SE_DACL_PROTECTED 0x1000
#endif
#ifndef PROTECTED_DACL_SECURITY_INFORMATION
#define PROTECTED_DACL_SECURITY_INFORMATION 0x80000000u
#endif
#ifndef UNPROTECTED_DACL_SECURITY_INFORMATION
#define UNPROTECTED_DACL_SECURITY_INFORMATION 0x20000000u
#endif
#define MP_FILE_RENAME_INFO_EX_CLASS ((FILE_INFO_BY_HANDLE_CLASS)22)
typedef struct {
  DWORD Flags;
  HANDLE RootDirectory;
  DWORD FileNameLength;
  WCHAR FileName[1];
} MP_FILE_RENAME_INFO_EX;
#else
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#if defined(__linux__)
#include <sys/syscall.h>
#include <sys/xattr.h>
#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE 1u
#endif
#elif defined(__APPLE__)
#include <sys/acl.h>
#endif
#ifndef O_CLOEXEC
#define O_CLOEXEC 0
#endif
#ifndef O_DIRECTORY
#define O_DIRECTORY 0
#endif
#ifndef O_NOFOLLOW
#define O_NOFOLLOW 0
#endif
#endif

/* Independent hard upper bound for version-token re-verification reads (1 MiB). */
#define MP_MAX_VERIFY_BYTES ((uint64_t)1048576u)

enum {
  MP_IO_OK = 0,
  MP_IO_NOT_FOUND = 1,
  MP_IO_PERMISSION_DENIED = 2,
  MP_IO_TOO_LARGE = 3,
  MP_IO_INVALID_UTF8 = 4,
  MP_IO_FAILURE = 5,
  MP_IO_CONFLICT = 6
};

enum {
  MP_DETAIL_NONE = 0,
  MP_DETAIL_EMPTY_PATH = 1,
  MP_DETAIL_NUL_IN_PATH = 2,
  MP_DETAIL_IS_DIRECTORY = 3,
  MP_DETAIL_BROKEN_PIPE = 4,
  MP_DETAIL_DANGLING_LINK = 5,
  MP_DETAIL_SYMLINK_LOOP = 6,
  MP_DETAIL_WRITE_FAILED = 7,
  MP_DETAIL_REPLACE_FAILED = 8,
  MP_DETAIL_STDIO_INIT_FAILED = 9,
  MP_DETAIL_INVALID_ARG = 10,
  MP_DETAIL_OOM = 11,
  MP_DETAIL_CONCURRENT_MOD = 12,
  MP_DETAIL_SYMLINK_SWAP = 13,
  MP_DETAIL_ACL_FAILED = 14,
  MP_DETAIL_FLUSH_FAILED = 15,
  MP_DETAIL_METADATA_FAILED = 16
};

static uint64_t g_tmp_seq = 0;

#if !defined(_WIN32)
static mode_t g_saved_umask = 0022;
static int g_umask_initialized = 0;
#endif

#if defined(MOONPRQL_IO_BRIDGE_TEST)
typedef struct {
  int fail_read_version_meta;
  int fail_vol_info_winerr;
  int fail_get_acl;
  int fail_set_acl;
  int fail_flush_errno_or_winerr;
  int force_win_rename_fallback;
  int force_posix_linkat_fallback;
  int fail_replace_errno_or_winerr;
  void (*after_read_eof_hook)(void *ctx);
  void *after_read_eof_ctx;
  void (*before_device_open_hook)(void *ctx);
  void *before_device_open_ctx;
  void (*before_orig_openat_hook)(void *ctx);
  void *before_orig_openat_ctx;
  void (*before_tmp_write_hook)(int fd, void *ctx);
  void *before_tmp_write_ctx;
  void (*before_commit_hook)(void *ctx);
  void *before_commit_ctx;
  void (*after_check_hook)(void *ctx);
  void *after_check_ctx;
  void (*after_win_primary_fail_hook)(void *ctx);
  void *after_win_primary_fail_ctx;
  int used_win_fallback;
  int used_posix_renameat2;
  uint64_t last_verify_bytes_read;
} MpIoTestHooks;

static MpIoTestHooks g_test_hooks;

void moonprql_test_reset_hooks(void) {
  memset(&g_test_hooks, 0, sizeof(g_test_hooks));
}

MpIoTestHooks *moonprql_test_hooks(void) {
  return &g_test_hooks;
}
#endif

/* ==================== Minimal Pure-C SHA-256 ==================== */

typedef struct {
  uint32_t state[8];
  uint64_t bitlen;
  uint8_t data[64];
  size_t datalen;
} MpSha256Ctx;

static const uint32_t MP_SHA256_K[64] = {
  0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u,
  0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
  0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
  0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
  0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu,
  0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
  0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u,
  0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
  0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
  0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
  0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u,
  0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
  0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u,
  0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
  0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
  0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
};

static uint32_t mp_rotr32(uint32_t x, unsigned int n) {
  return (x >> n) | (x << (32u - n));
}

static void mp_sha256_transform(MpSha256Ctx *ctx, const uint8_t block[64]) {
  uint32_t m[64];
  for (int i = 0; i < 16; ++i) {
    m[i] = ((uint32_t)block[i * 4] << 24) |
           ((uint32_t)block[i * 4 + 1] << 16) |
           ((uint32_t)block[i * 4 + 2] << 8) |
           ((uint32_t)block[i * 4 + 3]);
  }
  for (int i = 16; i < 64; ++i) {
    uint32_t s0 = mp_rotr32(m[i - 15], 7) ^ mp_rotr32(m[i - 15], 18) ^ (m[i - 15] >> 3);
    uint32_t s1 = mp_rotr32(m[i - 2], 17) ^ mp_rotr32(m[i - 2], 19) ^ (m[i - 2] >> 10);
    m[i] = m[i - 16] + s0 + m[i - 7] + s1;
  }
  uint32_t a = ctx->state[0];
  uint32_t b = ctx->state[1];
  uint32_t c = ctx->state[2];
  uint32_t d = ctx->state[3];
  uint32_t e = ctx->state[4];
  uint32_t f = ctx->state[5];
  uint32_t g = ctx->state[6];
  uint32_t h = ctx->state[7];
  for (int i = 0; i < 64; ++i) {
    uint32_t s1 = mp_rotr32(e, 6) ^ mp_rotr32(e, 11) ^ mp_rotr32(e, 25);
    uint32_t ch = (e & f) ^ ((~e) & g);
    uint32_t t1 = h + s1 + ch + MP_SHA256_K[i] + m[i];
    uint32_t s0 = mp_rotr32(a, 2) ^ mp_rotr32(a, 13) ^ mp_rotr32(a, 22);
    uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
    uint32_t t2 = s0 + maj;
    h = g;
    g = f;
    f = e;
    e = d + t1;
    d = c;
    c = b;
    b = a;
    a = t1 + t2;
  }
  ctx->state[0] += a;
  ctx->state[1] += b;
  ctx->state[2] += c;
  ctx->state[3] += d;
  ctx->state[4] += e;
  ctx->state[5] += f;
  ctx->state[6] += g;
  ctx->state[7] += h;
}

static void mp_sha256_init(MpSha256Ctx *ctx) {
  ctx->datalen = 0;
  ctx->bitlen = 0;
  ctx->state[0] = 0x6a09e667u;
  ctx->state[1] = 0xbb67ae85u;
  ctx->state[2] = 0x3c6ef372u;
  ctx->state[3] = 0xa54ff53au;
  ctx->state[4] = 0x510e527fu;
  ctx->state[5] = 0x9b05688cu;
  ctx->state[6] = 0x1f83d9abu;
  ctx->state[7] = 0x5be0cd19u;
}

static void mp_sha256_update(MpSha256Ctx *ctx, const uint8_t *data, size_t len) {
  for (size_t i = 0; i < len; ++i) {
    ctx->data[ctx->datalen++] = data[i];
    if (ctx->datalen == 64) {
      mp_sha256_transform(ctx, ctx->data);
      ctx->bitlen += 512u;
      ctx->datalen = 0;
    }
  }
}

static void mp_sha256_final_hex(MpSha256Ctx *ctx, char out_hex[65]) {
  size_t i = ctx->datalen;
  ctx->bitlen += (uint64_t)ctx->datalen * 8u;
  ctx->data[i++] = 0x80u;
  if (i > 56) {
    while (i < 64) {
      ctx->data[i++] = 0;
    }
    mp_sha256_transform(ctx, ctx->data);
    i = 0;
  }
  while (i < 56) {
    ctx->data[i++] = 0;
  }
  for (int shift = 56; shift >= 0; shift -= 8) {
    ctx->data[i++] = (uint8_t)((ctx->bitlen >> shift) & 0xffu);
  }
  mp_sha256_transform(ctx, ctx->data);

  static const char HEX[] = "0123456789abcdef";
  for (int w = 0; w < 8; ++w) {
    uint32_t v = ctx->state[w];
    out_hex[w * 8 + 0] = HEX[(v >> 28) & 0xfu];
    out_hex[w * 8 + 1] = HEX[(v >> 24) & 0xfu];
    out_hex[w * 8 + 2] = HEX[(v >> 20) & 0xfu];
    out_hex[w * 8 + 3] = HEX[(v >> 16) & 0xfu];
    out_hex[w * 8 + 4] = HEX[(v >> 12) & 0xfu];
    out_hex[w * 8 + 5] = HEX[(v >> 8) & 0xfu];
    out_hex[w * 8 + 6] = HEX[(v >> 4) & 0xfu];
    out_hex[w * 8 + 7] = HEX[v & 0xfu];
  }
  out_hex[64] = '\0';
}

/* ==================== Status Mapping ==================== */

static void set_status(int32_t *out_status, int32_t code, int32_t detail) {
  if (out_status != NULL) {
    out_status[0] = code;
    out_status[1] = detail;
  }
}

static void map_errno_status(int err, int32_t *out_status, int32_t fallback_detail) {
  switch (err) {
    case ENOENT:
#ifdef ENOTDIR
    case ENOTDIR:
#endif
      set_status(out_status, MP_IO_NOT_FOUND, MP_DETAIL_NONE);
      return;
    case EACCES:
    case EPERM:
#ifdef EROFS
    case EROFS:
#endif
      set_status(out_status, MP_IO_PERMISSION_DENIED, fallback_detail);
      return;
    case EISDIR:
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
      return;
#ifdef EPIPE
    case EPIPE:
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_BROKEN_PIPE);
      return;
#endif
#ifdef ELOOP
    case ELOOP:
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_SYMLINK_LOOP);
      return;
#endif
    case ENOMEM:
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
      return;
    default:
      set_status(out_status, MP_IO_FAILURE, fallback_detail);
      return;
  }
}

#if defined(_WIN32)
static void map_winerr_status(DWORD err, int32_t *out_status, int32_t fallback_detail) {
  switch (err) {
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
    case ERROR_INVALID_DRIVE:
    case ERROR_BAD_NETPATH:
      set_status(out_status, MP_IO_NOT_FOUND, MP_DETAIL_NONE);
      return;
    case ERROR_ACCESS_DENIED:
    case ERROR_SHARING_VIOLATION:
    case ERROR_LOCK_VIOLATION:
    case ERROR_WRITE_PROTECT:
      set_status(out_status, MP_IO_PERMISSION_DENIED, fallback_detail);
      return;
    case ERROR_BROKEN_PIPE:
    case ERROR_NO_DATA:
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_BROKEN_PIPE);
      return;
    case ERROR_NOT_ENOUGH_MEMORY:
    case ERROR_OUTOFMEMORY:
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
      return;
    default:
      set_status(out_status, MP_IO_FAILURE, fallback_detail);
      return;
  }
}

typedef BOOL(WINAPI *MpOpenProcessTokenFn)(HANDLE, DWORD, PHANDLE);
typedef BOOL(WINAPI *MpGetTokenInformationFn)(HANDLE, TOKEN_INFORMATION_CLASS, LPVOID, DWORD, PDWORD);
typedef BOOL(WINAPI *MpInitSdFn)(PSECURITY_DESCRIPTOR, DWORD);
typedef BOOL(WINAPI *MpSetSdDaclFn)(PSECURITY_DESCRIPTOR, BOOL, PACL, BOOL);
typedef BOOL(WINAPI *MpSetSdCtrlFn)(PSECURITY_DESCRIPTOR, SECURITY_DESCRIPTOR_CONTROL, SECURITY_DESCRIPTOR_CONTROL);
typedef BOOL(WINAPI *MpGetSdCtrlFn)(PSECURITY_DESCRIPTOR, PSECURITY_DESCRIPTOR_CONTROL, LPDWORD);
typedef BOOL(WINAPI *MpInitAclFn)(PACL, DWORD, DWORD);
typedef BOOL(WINAPI *MpAddAceFn)(PACL, DWORD, DWORD, PSID);
typedef DWORD(WINAPI *MpGetLengthSidFn)(PSID);
typedef DWORD(WINAPI *MpGetSecInfoFn)(HANDLE, SE_OBJECT_TYPE, SECURITY_INFORMATION, PSID *, PSID *, PACL *, PACL *, PSECURITY_DESCRIPTOR *);
typedef DWORD(WINAPI *MpSetSecInfoFn)(HANDLE, SE_OBJECT_TYPE, SECURITY_INFORMATION, PSID, PSID, PACL, PACL);

typedef struct {
  HMODULE mod;
  MpOpenProcessTokenFn OpenProcessToken;
  MpGetTokenInformationFn GetTokenInformation;
  MpInitSdFn InitializeSecurityDescriptor;
  MpSetSdDaclFn SetSecurityDescriptorDacl;
  MpSetSdCtrlFn SetSecurityDescriptorControl;
  MpGetSdCtrlFn GetSecurityDescriptorControl;
  MpInitAclFn InitializeAcl;
  MpAddAceFn AddAccessAllowedAce;
  MpGetLengthSidFn GetLengthSid;
  MpGetSecInfoFn GetSecurityInfo;
  MpSetSecInfoFn SetSecurityInfo;
} MpAdvapi;

static int load_proc_ptr(HMODULE mod, const char *name, void *dst) {
  FARPROC p = GetProcAddress(mod, name);
  if (p == NULL) {
    return 0;
  }
  memcpy(dst, &p, sizeof(p));
  return 1;
}

static int load_advapi(MpAdvapi *api) {
  memset(api, 0, sizeof(*api));
  HMODULE mod = LoadLibraryExW(L"advapi32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (mod == NULL && GetLastError() == ERROR_INVALID_PARAMETER) {
    mod = LoadLibraryW(L"advapi32.dll");
  }
  if (mod == NULL) {
    return 0;
  }
  api->mod = mod;
  if (!load_proc_ptr(mod, "OpenProcessToken", &api->OpenProcessToken) ||
      !load_proc_ptr(mod, "GetTokenInformation", &api->GetTokenInformation) ||
      !load_proc_ptr(mod, "InitializeSecurityDescriptor", &api->InitializeSecurityDescriptor) ||
      !load_proc_ptr(mod, "SetSecurityDescriptorDacl", &api->SetSecurityDescriptorDacl) ||
      !load_proc_ptr(mod, "SetSecurityDescriptorControl", &api->SetSecurityDescriptorControl) ||
      !load_proc_ptr(mod, "GetSecurityDescriptorControl", &api->GetSecurityDescriptorControl) ||
      !load_proc_ptr(mod, "InitializeAcl", &api->InitializeAcl) ||
      !load_proc_ptr(mod, "AddAccessAllowedAce", &api->AddAccessAllowedAce) ||
      !load_proc_ptr(mod, "GetLengthSid", &api->GetLengthSid) ||
      !load_proc_ptr(mod, "GetSecurityInfo", &api->GetSecurityInfo) ||
      !load_proc_ptr(mod, "SetSecurityInfo", &api->SetSecurityInfo)) {
    FreeLibrary(mod);
    api->mod = NULL;
    return 0;
  }
  return 1;
}

static void unload_advapi(MpAdvapi *api) {
  if (api->mod != NULL) {
    FreeLibrary(api->mod);
    api->mod = NULL;
  }
}

typedef struct {
  SECURITY_DESCRIPTOR sd;
  PACL dacl;
  unsigned char *token_user_buf;
} MpOwnerOnlySd;

static void free_owner_only_sd(MpOwnerOnlySd *o) {
  free(o->dacl);
  free(o->token_user_buf);
  o->dacl = NULL;
  o->token_user_buf = NULL;
}

static int build_owner_only_sd(const MpAdvapi *api, MpOwnerOnlySd *out) {
  memset(out, 0, sizeof(*out));
  HANDLE h_tok = NULL;
  if (!api->OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &h_tok)) {
    return 0;
  }
  DWORD needed = 0;
  api->GetTokenInformation(h_tok, TokenUser, NULL, 0, &needed);
  if (needed == 0) {
    CloseHandle(h_tok);
    return 0;
  }
  out->token_user_buf = (unsigned char *)malloc(needed);
  if (out->token_user_buf == NULL) {
    CloseHandle(h_tok);
    return 0;
  }
  if (!api->GetTokenInformation(h_tok, TokenUser, out->token_user_buf, needed, &needed)) {
    CloseHandle(h_tok);
    free_owner_only_sd(out);
    return 0;
  }
  CloseHandle(h_tok);

  TOKEN_USER *tu = (TOKEN_USER *)out->token_user_buf;
  DWORD sid_len = api->GetLengthSid(tu->User.Sid);
  DWORD acl_size = (DWORD)(sizeof(ACL) + sizeof(ACCESS_ALLOWED_ACE) - sizeof(DWORD) + sid_len);
  out->dacl = (PACL)malloc(acl_size);
  if (out->dacl == NULL) {
    free_owner_only_sd(out);
    return 0;
  }
  if (!api->InitializeAcl(out->dacl, acl_size, ACL_REVISION) ||
      !api->AddAccessAllowedAce(out->dacl, ACL_REVISION, FILE_ALL_ACCESS, tu->User.Sid) ||
      !api->InitializeSecurityDescriptor(&out->sd, SECURITY_DESCRIPTOR_REVISION) ||
      !api->SetSecurityDescriptorDacl(&out->sd, TRUE, out->dacl, FALSE) ||
      !api->SetSecurityDescriptorControl(&out->sd, SE_DACL_PROTECTED, SE_DACL_PROTECTED)) {
    free_owner_only_sd(out);
    return 0;
  }
  return 1;
}
#endif

/* ==================== Stdio Init ==================== */

MOONBIT_FFI_EXPORT
int32_t moonprql_init_stdio(void) {
#if defined(_WIN32)
  int fd_in = _fileno(stdin);
  int fd_out = _fileno(stdout);
  int fd_err = _fileno(stderr);
  if (fd_in < 0 || _setmode(fd_in, _O_BINARY) == -1) {
    return MP_IO_FAILURE;
  }
  if (fd_out < 0 || _setmode(fd_out, _O_BINARY) == -1) {
    return MP_IO_FAILURE;
  }
  if (fd_err < 0 || _setmode(fd_err, _O_BINARY) == -1) {
    return MP_IO_FAILURE;
  }
  (void)setvbuf(stdin, NULL, _IONBF, 0);
  return MP_IO_OK;
#else
  if (!g_umask_initialized) {
    mode_t m = umask(0);
    umask(m);
    g_saved_umask = m;
    g_umask_initialized = 1;
  }
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = SIG_IGN;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = 0;
  if (sigaction(SIGPIPE, &sa, NULL) != 0) {
    return MP_IO_FAILURE;
  }
  return MP_IO_OK;
#endif
}

/* ==================== Raw CLI Args ==================== */

#if !defined(_WIN32)
extern moonbit_bytes_t *moonbit_rt_get_cli_args(void);
#endif

MOONBIT_FFI_EXPORT
moonbit_bytes_t *moonprql_get_raw_argv(int32_t *out_status) {
  set_status(out_status, MP_IO_OK, MP_DETAIL_NONE);
#if defined(_WIN32)
  typedef LPWSTR *(WINAPI *CommandLineToArgvW_fn)(LPCWSTR, int *);
  HMODULE h_shell = LoadLibraryExW(
    L"shell32.dll",
    NULL,
    LOAD_LIBRARY_SEARCH_SYSTEM32
  );
  if (h_shell == NULL && GetLastError() == ERROR_INVALID_PARAMETER) {
    h_shell = LoadLibraryW(L"shell32.dll");
  }
  if (h_shell == NULL) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_INVALID_ARG);
    return (moonbit_bytes_t *)moonbit_empty_ref_array;
  }
  FARPROC proc = GetProcAddress(h_shell, "CommandLineToArgvW");
  if (proc == NULL) {
    FreeLibrary(h_shell);
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_INVALID_ARG);
    return (moonbit_bytes_t *)moonbit_empty_ref_array;
  }
  CommandLineToArgvW_fn cmd_to_argv_w = NULL;
  memcpy(&cmd_to_argv_w, &proc, sizeof(cmd_to_argv_w));

  LPWSTR cmdline = GetCommandLineW();
  if (cmdline == NULL) {
    FreeLibrary(h_shell);
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_INVALID_ARG);
    return (moonbit_bytes_t *)moonbit_empty_ref_array;
  }
  int argc = 0;
  LPWSTR *wargv = cmd_to_argv_w(cmdline, &argc);
  if (wargv == NULL || argc <= 0) {
    if (wargv != NULL) {
      LocalFree(wargv);
    }
    FreeLibrary(h_shell);
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_INVALID_ARG);
    return (moonbit_bytes_t *)moonbit_empty_ref_array;
  }

  moonbit_bytes_t *result = (moonbit_bytes_t *)moonbit_make_ref_array_raw((int32_t)argc);
  result[0] = moonbit_make_bytes_raw(0);
  int failed = 0;
  for (int i = 1; i < argc; ++i) {
    size_t wlen = wcslen(wargv[i]);
    if (wlen == 0) {
      result[i] = moonbit_make_bytes_raw(0);
      continue;
    }
    if (wlen > (size_t)INT_MAX) {
      failed = 1;
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_INVALID_ARG);
      result[i] = moonbit_make_bytes_raw(0);
      continue;
    }
    int needed = WideCharToMultiByte(
      CP_UTF8,
      WC_ERR_INVALID_CHARS,
      wargv[i],
      (int)wlen,
      NULL,
      0,
      NULL,
      NULL
    );
    if (needed <= 0) {
      if (!failed) {
        failed = 1;
        set_status(out_status, MP_IO_INVALID_UTF8, MP_DETAIL_INVALID_ARG);
      }
      result[i] = moonbit_make_bytes_raw(0);
      continue;
    }
    moonbit_bytes_t buf = moonbit_make_bytes_raw((int32_t)needed);
    int written = WideCharToMultiByte(
      CP_UTF8,
      WC_ERR_INVALID_CHARS,
      wargv[i],
      (int)wlen,
      (LPSTR)buf,
      needed,
      NULL,
      NULL
    );
    if (written != needed) {
      if (!failed) {
        failed = 1;
        set_status(out_status, MP_IO_INVALID_UTF8, MP_DETAIL_INVALID_ARG);
      }
      result[i] = moonbit_make_bytes_raw(0);
      continue;
    }
    result[i] = buf;
  }

  LocalFree(wargv);
  FreeLibrary(h_shell);
  return result;
#else
  return moonbit_rt_get_cli_args();
#endif
}

/* ==================== Path Helpers ==================== */

#if defined(_WIN32)
static wchar_t *utf8_path_to_wide(moonbit_bytes_t path_bytes, int32_t *out_status) {
  int32_t len = Moonbit_array_length(path_bytes);
  if (len <= 0) {
    set_status(out_status, MP_IO_NOT_FOUND, MP_DETAIL_EMPTY_PATH);
    return NULL;
  }
  if (memchr(path_bytes, 0, (size_t)len) != NULL) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_NUL_IN_PATH);
    return NULL;
  }
  int wlen = MultiByteToWideChar(
    CP_UTF8,
    MB_ERR_INVALID_CHARS,
    (const char *)path_bytes,
    (int)len,
    NULL,
    0
  );
  if (wlen <= 0) {
    set_status(out_status, MP_IO_INVALID_UTF8, MP_DETAIL_NONE);
    return NULL;
  }
  wchar_t *wpath = (wchar_t *)malloc(((size_t)wlen + 1) * sizeof(wchar_t));
  if (wpath == NULL) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    return NULL;
  }
  int converted = MultiByteToWideChar(
    CP_UTF8,
    MB_ERR_INVALID_CHARS,
    (const char *)path_bytes,
    (int)len,
    wpath,
    wlen
  );
  if (converted != wlen) {
    free(wpath);
    set_status(out_status, MP_IO_INVALID_UTF8, MP_DETAIL_NONE);
    return NULL;
  }
  wpath[wlen] = L'\0';
  return wpath;
}

static wchar_t *resolve_win_final_path(HANDLE h, int32_t *out_status) {
  DWORD needed = GetFinalPathNameByHandleW(
    h,
    NULL,
    0,
    FILE_NAME_NORMALIZED | VOLUME_NAME_DOS
  );
  if (needed == 0) {
    map_winerr_status(GetLastError(), out_status, MP_DETAIL_NONE);
    return NULL;
  }
  wchar_t *buf = (wchar_t *)malloc(((size_t)needed + 1) * sizeof(wchar_t));
  if (buf == NULL) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    return NULL;
  }
  DWORD got = GetFinalPathNameByHandleW(
    h,
    buf,
    needed + 1,
    FILE_NAME_NORMALIZED | VOLUME_NAME_DOS
  );
  if (got == 0 || got > needed) {
    DWORD err = GetLastError();
    free(buf);
    map_winerr_status(err, out_status, MP_DETAIL_NONE);
    return NULL;
  }
  buf[got] = L'\0';
  return buf;
}

static wchar_t *resolve_win_full_path(const wchar_t *wpath, int32_t *out_status) {
  DWORD needed = GetFullPathNameW(wpath, 0, NULL, NULL);
  if (needed == 0) {
    map_winerr_status(GetLastError(), out_status, MP_DETAIL_NONE);
    return NULL;
  }
  wchar_t *buf = (wchar_t *)malloc(((size_t)needed + 1) * sizeof(wchar_t));
  if (buf == NULL) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    return NULL;
  }
  DWORD got = GetFullPathNameW(wpath, needed + 1, buf, NULL);
  if (got == 0 || got > needed) {
    DWORD err = GetLastError();
    free(buf);
    map_winerr_status(err, out_status, MP_DETAIL_NONE);
    return NULL;
  }
  buf[got] = L'\0';
  return buf;
}

static int split_win_parent_and_leaf(
  const wchar_t *full_path,
  wchar_t **parent_out,
  wchar_t **leaf_out,
  int32_t *out_status
) {
  size_t n = wcslen(full_path);
  if (n == 0 || full_path[n - 1] == L'\\' || full_path[n - 1] == L'/') {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
    return 0;
  }
  size_t sep = n;
  for (size_t i = n; i > 0; --i) {
    if (full_path[i - 1] == L'\\' || full_path[i - 1] == L'/') {
      sep = i - 1;
      break;
    }
  }
  if (sep == n || sep + 1 >= n) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_NONE);
    return 0;
  }
  size_t parent_len = sep;
  if (parent_len == 0 || (parent_len >= 2 && full_path[parent_len - 1] == L':')) {
    parent_len = sep + 1;
  }
  size_t leaf_len = n - (sep + 1);
  wchar_t *parent = (wchar_t *)malloc((parent_len + 1) * sizeof(wchar_t));
  wchar_t *leaf = (wchar_t *)malloc((leaf_len + 1) * sizeof(wchar_t));
  if (parent == NULL || leaf == NULL) {
    free(parent);
    free(leaf);
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    return 0;
  }
  memcpy(parent, full_path, parent_len * sizeof(wchar_t));
  parent[parent_len] = L'\0';
  memcpy(leaf, full_path + sep + 1, leaf_len * sizeof(wchar_t));
  leaf[leaf_len] = L'\0';
  *parent_out = parent;
  *leaf_out = leaf;
  return 1;
}

static wchar_t *join_win_dir_and_name(const wchar_t *dir, const wchar_t *name) {
  size_t dlen = wcslen(dir);
  size_t nlen = wcslen(name);
  int has_sep = (dlen > 0 && (dir[dlen - 1] == L'\\' || dir[dlen - 1] == L'/'));
  size_t total = dlen + (has_sep ? 0 : 1) + nlen;
  wchar_t *out = (wchar_t *)malloc((total + 1) * sizeof(wchar_t));
  if (out == NULL) {
    return NULL;
  }
  memcpy(out, dir, dlen * sizeof(wchar_t));
  size_t pos = dlen;
  if (!has_sep) {
    out[pos++] = L'\\';
  }
  memcpy(out + pos, name, nlen * sizeof(wchar_t));
  out[total] = L'\0';
  return out;
}

static wchar_t *build_win_short_temp_path(const wchar_t *dir_final, uint64_t seq) {
  wchar_t name[96];
  int nlen = swprintf(
    name,
    96,
    L".moonprql.tmp.%lu.%llu",
    (unsigned long)GetCurrentProcessId(),
    (unsigned long long)seq
  );
  if (nlen <= 0) {
    return NULL;
  }
  return join_win_dir_and_name(dir_final, name);
}
#else
static char *utf8_path_to_cstr(moonbit_bytes_t path_bytes, int32_t *out_status) {
  int32_t len = Moonbit_array_length(path_bytes);
  if (len <= 0) {
    set_status(out_status, MP_IO_NOT_FOUND, MP_DETAIL_EMPTY_PATH);
    return NULL;
  }
  if (memchr(path_bytes, 0, (size_t)len) != NULL) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_NUL_IN_PATH);
    return NULL;
  }
  char *cpath = (char *)malloc((size_t)len + 1);
  if (cpath == NULL) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    return NULL;
  }
  memcpy(cpath, path_bytes, (size_t)len);
  cpath[len] = '\0';
  return cpath;
}

static int split_posix_parent_and_leaf(
  const char *path,
  char **parent_out,
  char **leaf_out,
  int32_t *out_status
) {
  size_t n = strlen(path);
  if (n == 0 || path[n - 1] == '/') {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
    return 0;
  }
  size_t sep = n;
  for (size_t i = n; i > 0; --i) {
    if (path[i - 1] == '/') {
      sep = i - 1;
      break;
    }
  }
  const char *p_src;
  size_t p_len;
  const char *l_src;
  size_t l_len;
  if (sep == n) {
    p_src = ".";
    p_len = 1;
    l_src = path;
    l_len = n;
  } else {
    p_src = (sep == 0) ? "/" : path;
    p_len = (sep == 0) ? 1 : sep;
    l_src = path + sep + 1;
    l_len = n - (sep + 1);
  }
  if (l_len == 0 || strcmp(l_src, ".") == 0 || strcmp(l_src, "..") == 0) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
    return 0;
  }
  char *parent = (char *)malloc(p_len + 1);
  char *leaf = (char *)malloc(l_len + 1);
  if (parent == NULL || leaf == NULL) {
    free(parent);
    free(leaf);
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    return 0;
  }
  memcpy(parent, p_src, p_len);
  parent[p_len] = '\0';
  memcpy(leaf, l_src, l_len);
  leaf[l_len] = '\0';
  *parent_out = parent;
  *leaf_out = leaf;
  return 1;
}
#endif

/* ==================== Bounded Version Token Computation & Verification ==================== */

static int parse_hex_u64_field(const char **p, uint64_t *out, char delim) {
  const char *s = *p;
  if (*s == '\0' || *s == delim) {
    return 0;
  }
  uint64_t val = 0;
  int digits = 0;
  while (*s != '\0' && *s != delim) {
    uint64_t d;
    if (*s >= '0' && *s <= '9') {
      d = (uint64_t)(*s - '0');
    } else if (*s >= 'a' && *s <= 'f') {
      d = (uint64_t)(*s - 'a' + 10);
    } else if (*s >= 'A' && *s <= 'F') {
      d = (uint64_t)(*s - 'A' + 10);
    } else {
      return 0;
    }
    if (digits >= 16) {
      return 0;
    }
    val = (val << 4) | d;
    digits++;
    s++;
  }
  if (*s != delim) {
    return 0;
  }
  *out = val;
  *p = s + 1;
  return 1;
}

#if defined(_WIN32)
static int format_win_version_token(
  HANDLE h,
  const uint8_t *content,
  size_t content_len,
  char out_buf[256]
) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.fail_read_version_meta) {
    return 0;
  }
#endif
  BY_HANDLE_FILE_INFORMATION fi;
  if (!GetFileInformationByHandle(h, &fi)) {
    return 0;
  }
  uint64_t meta_size = ((uint64_t)fi.nFileSizeHigh << 32) | (uint64_t)fi.nFileSizeLow;
  if (meta_size != (uint64_t)content_len || meta_size > MP_MAX_VERIFY_BYTES) {
    return 0;
  }
  long long ctime_val = 0;
  FILE_BASIC_INFO bi;
  if (GetFileInformationByHandleEx(h, FileBasicInfo, &bi, (DWORD)sizeof(bi))) {
    ctime_val = (long long)bi.ChangeTime.QuadPart;
  }
  MpSha256Ctx sha;
  mp_sha256_init(&sha);
  if (content_len > 0) {
    mp_sha256_update(&sha, content, content_len);
  }
  char hex[65];
  mp_sha256_final_hex(&sha, hex);
  int n = snprintf(
    out_buf,
    256,
    "v1:win:%lx:%lx:%lx:%lx:%lx:%lx:%lx:%llx:%s",
    (unsigned long)fi.dwVolumeSerialNumber,
    (unsigned long)fi.nFileIndexHigh,
    (unsigned long)fi.nFileIndexLow,
    (unsigned long)fi.nFileSizeHigh,
    (unsigned long)fi.nFileSizeLow,
    (unsigned long)fi.ftLastWriteTime.dwHighDateTime,
    (unsigned long)fi.ftLastWriteTime.dwLowDateTime,
    (unsigned long long)ctime_val,
    hex
  );
  return (n > 0 && n < 256);
}

static int verify_win_handle_version_bounded(HANDLE h, moonbit_bytes_t expected_bytes) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  g_test_hooks.last_verify_bytes_read = 0;
#endif
  int32_t exp_len = Moonbit_array_length(expected_bytes);
  if (exp_len <= 0 || exp_len >= 256) {
    return 0;
  }
  char exp_str[256];
  memcpy(exp_str, expected_bytes, (size_t)exp_len);
  exp_str[exp_len] = '\0';
  if (strncmp(exp_str, "v1:win:", 7) != 0) {
    return 0;
  }
  const char *p = exp_str + 7;
  uint64_t ev, eih, eil, esh, esl, emh, eml, ect;
  if (!parse_hex_u64_field(&p, &ev, ':') ||
      !parse_hex_u64_field(&p, &eih, ':') ||
      !parse_hex_u64_field(&p, &eil, ':') ||
      !parse_hex_u64_field(&p, &esh, ':') ||
      !parse_hex_u64_field(&p, &esl, ':') ||
      !parse_hex_u64_field(&p, &emh, ':') ||
      !parse_hex_u64_field(&p, &eml, ':') ||
      !parse_hex_u64_field(&p, &ect, ':') ||
      strlen(p) != 64) {
    return 0;
  }

  uint64_t expected_size = (esh << 32) | esl;
  if (expected_size > MP_MAX_VERIFY_BYTES) {
    return 0;
  }

  BY_HANDLE_FILE_INFORMATION fi;
  if (!GetFileInformationByHandle(h, &fi)) {
    return 0;
  }
  long long ctime_val = 0;
  FILE_BASIC_INFO bi;
  if (GetFileInformationByHandleEx(h, FileBasicInfo, &bi, (DWORD)sizeof(bi))) {
    ctime_val = (long long)bi.ChangeTime.QuadPart;
  }
  if ((uint64_t)fi.dwVolumeSerialNumber != ev ||
      (uint64_t)fi.nFileIndexHigh != eih ||
      (uint64_t)fi.nFileIndexLow != eil ||
      (uint64_t)fi.nFileSizeHigh != esh ||
      (uint64_t)fi.nFileSizeLow != esl ||
      (uint64_t)fi.ftLastWriteTime.dwHighDateTime != emh ||
      (uint64_t)fi.ftLastWriteTime.dwLowDateTime != eml ||
      (uint64_t)ctime_val != ect) {
    return 0;
  }

  LARGE_INTEGER zero;
  zero.QuadPart = 0;
  if (!SetFilePointerEx(h, zero, NULL, FILE_BEGIN)) {
    return 0;
  }
  MpSha256Ctx sha;
  mp_sha256_init(&sha);
  uint8_t chunk[16384];
  uint64_t total = 0;
  for (;;) {
    uint64_t rem_plus_one = (expected_size - total) + 1u;
    DWORD to_read = (rem_plus_one < (uint64_t)sizeof(chunk))
                      ? (DWORD)rem_plus_one
                      : (DWORD)sizeof(chunk);
    DWORD got = 0;
    BOOL ok = ReadFile(h, chunk, to_read, &got, NULL);
    if (!ok) {
      DWORD err = GetLastError();
      if (err == ERROR_HANDLE_EOF || err == ERROR_BROKEN_PIPE) {
        break;
      }
      return 0;
    }
    if (got == 0) {
      break;
    }
    total += (uint64_t)got;
#if defined(MOONPRQL_IO_BRIDGE_TEST)
    g_test_hooks.last_verify_bytes_read = total;
#endif
    if (total > expected_size) {
      return 0;
    }
    mp_sha256_update(&sha, chunk, (size_t)got);
  }
  if (total != expected_size) {
    return 0;
  }
  char hex[65];
  mp_sha256_final_hex(&sha, hex);
  return memcmp(hex, p, 64) == 0;
}
#else
static void stat_times(
  const struct stat *st,
  long long *mt_s,
  long long *mt_ns,
  long long *ct_s,
  long long *ct_ns
) {
#if defined(__APPLE__)
  *mt_s = (long long)st->st_mtimespec.tv_sec;
  *mt_ns = (long long)st->st_mtimespec.tv_nsec;
  *ct_s = (long long)st->st_ctimespec.tv_sec;
  *ct_ns = (long long)st->st_ctimespec.tv_nsec;
#else
  *mt_s = (long long)st->st_mtim.tv_sec;
  *mt_ns = (long long)st->st_mtim.tv_nsec;
  *ct_s = (long long)st->st_ctim.tv_sec;
  *ct_ns = (long long)st->st_ctim.tv_nsec;
#endif
}

static int format_posix_version_token(
  const struct stat *st,
  const uint8_t *content,
  size_t content_len,
  char out_buf[256]
) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.fail_read_version_meta) {
    return 0;
  }
#endif
  if (st->st_size < 0 ||
      (uint64_t)st->st_size != (uint64_t)content_len ||
      (uint64_t)st->st_size > MP_MAX_VERIFY_BYTES) {
    return 0;
  }
  long long mt_s, mt_ns, ct_s, ct_ns;
  stat_times(st, &mt_s, &mt_ns, &ct_s, &ct_ns);
  MpSha256Ctx sha;
  mp_sha256_init(&sha);
  if (content_len > 0) {
    mp_sha256_update(&sha, content, content_len);
  }
  char hex[65];
  mp_sha256_final_hex(&sha, hex);
  int n = snprintf(
    out_buf,
    256,
    "v1:posix:%llx:%llx:%llx:%llx:%llx:%llx:%llx:%s",
    (unsigned long long)st->st_dev,
    (unsigned long long)st->st_ino,
    (unsigned long long)st->st_size,
    (unsigned long long)mt_s,
    (unsigned long long)mt_ns,
    (unsigned long long)ct_s,
    (unsigned long long)ct_ns,
    hex
  );
  return (n > 0 && n < 256);
}

static int verify_posix_fd_version_bounded(
  int fd,
  struct stat *st_out,
  moonbit_bytes_t expected_bytes
) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  g_test_hooks.last_verify_bytes_read = 0;
#endif
  int32_t exp_len = Moonbit_array_length(expected_bytes);
  if (exp_len <= 0 || exp_len >= 256) {
    return 0;
  }
  char exp_str[256];
  memcpy(exp_str, expected_bytes, (size_t)exp_len);
  exp_str[exp_len] = '\0';
  if (strncmp(exp_str, "v1:posix:", 9) != 0) {
    return 0;
  }
  const char *p = exp_str + 9;
  uint64_t edev, eino, esize, emts, emtns, ects, ectns;
  if (!parse_hex_u64_field(&p, &edev, ':') ||
      !parse_hex_u64_field(&p, &eino, ':') ||
      !parse_hex_u64_field(&p, &esize, ':') ||
      !parse_hex_u64_field(&p, &emts, ':') ||
      !parse_hex_u64_field(&p, &emtns, ':') ||
      !parse_hex_u64_field(&p, &ects, ':') ||
      !parse_hex_u64_field(&p, &ectns, ':') ||
      strlen(p) != 64) {
    return 0;
  }
  if (esize > MP_MAX_VERIFY_BYTES) {
    return 0;
  }

  if (fstat(fd, st_out) != 0) {
    return 0;
  }
  long long mt_s, mt_ns, ct_s, ct_ns;
  stat_times(st_out, &mt_s, &mt_ns, &ct_s, &ct_ns);
  if ((uint64_t)st_out->st_dev != edev ||
      (uint64_t)st_out->st_ino != eino ||
      st_out->st_size < 0 ||
      (uint64_t)st_out->st_size != esize ||
      (uint64_t)mt_s != emts ||
      (uint64_t)mt_ns != emtns ||
      (uint64_t)ct_s != ects ||
      (uint64_t)ct_ns != ectns) {
    return 0;
  }

  if (lseek(fd, 0, SEEK_SET) < 0) {
    return 0;
  }
  MpSha256Ctx sha;
  mp_sha256_init(&sha);
  uint8_t chunk[16384];
  uint64_t total = 0;
  for (;;) {
    uint64_t rem_plus_one = (esize - total) + 1u;
    size_t to_read = (rem_plus_one < (uint64_t)sizeof(chunk))
                       ? (size_t)rem_plus_one
                       : sizeof(chunk);
    ssize_t n;
    do {
      n = read(fd, chunk, to_read);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
      return 0;
    }
    if (n == 0) {
      break;
    }
    total += (uint64_t)n;
#if defined(MOONPRQL_IO_BRIDGE_TEST)
    g_test_hooks.last_verify_bytes_read = total;
#endif
    if (total > esize) {
      return 0;
    }
    mp_sha256_update(&sha, chunk, (size_t)n);
  }
  if (total != esize) {
    return 0;
  }
  char hex[65];
  mp_sha256_final_hex(&sha, hex);
  return memcmp(hex, p, 64) == 0;
}
#endif

/* ==================== Capped Readers ==================== */

static int grow_read_buffer(
  unsigned char **buf_ptr,
  size_t *cap_ptr,
  size_t needed,
  size_t hard_cap,
  int32_t *out_status
) {
  if (needed <= *cap_ptr) {
    return 1;
  }
  size_t new_cap = (*cap_ptr == 0) ? 4096 : (*cap_ptr * 2);
  if (new_cap < needed) {
    new_cap = needed;
  }
  if (new_cap > hard_cap) {
    new_cap = hard_cap;
  }
  unsigned char *next = (unsigned char *)realloc(*buf_ptr, new_cap);
  if (next == NULL) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    return 0;
  }
  *buf_ptr = next;
  *cap_ptr = new_cap;
  return 1;
}

static moonbit_bytes_t make_bytes_copy(const void *src, size_t len) {
  moonbit_bytes_t b = moonbit_make_bytes_raw((int32_t)len);
  if (len > 0) {
    memcpy(b, src, len);
  }
  return b;
}

static moonbit_bytes_t *make_read_pair_empty(void) {
  moonbit_bytes_t *pair = (moonbit_bytes_t *)moonbit_make_ref_array_raw(2);
  pair[0] = moonbit_make_bytes_raw(0);
  pair[1] = moonbit_make_bytes_raw(0);
  return pair;
}

MOONBIT_FFI_EXPORT
moonbit_bytes_t moonprql_read_stdin(int32_t max_bytes, int32_t *out_status) {
  if (max_bytes < 0) {
    set_status(out_status, MP_IO_TOO_LARGE, MP_DETAIL_NONE);
    return moonbit_make_bytes_raw(0);
  }
  size_t limit = (size_t)max_bytes;
  size_t hard_cap = limit + 1;
  unsigned char *buf = NULL;
  size_t cap = 0;
  size_t len = 0;

#if defined(_WIN32)
  for (;;) {
    size_t rem_plus_one = (limit - len) + 1;
    size_t chunk = (rem_plus_one < 16384) ? rem_plus_one : 16384;
    if (!grow_read_buffer(&buf, &cap, len + chunk, hard_cap, out_status)) {
      free(buf);
      return moonbit_make_bytes_raw(0);
    }
    errno = 0;
    size_t n = fread(buf + len, 1, chunk, stdin);
    len += n;
    if (len > limit) {
      free(buf);
      set_status(out_status, MP_IO_TOO_LARGE, MP_DETAIL_NONE);
      return moonbit_make_bytes_raw(0);
    }
    if (n < chunk) {
      if (ferror(stdin)) {
        int saved = errno;
        clearerr(stdin);
        free(buf);
        map_errno_status(saved, out_status, MP_DETAIL_NONE);
        return moonbit_make_bytes_raw(0);
      }
      if (feof(stdin)) {
        break;
      }
      free(buf);
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_NONE);
      return moonbit_make_bytes_raw(0);
    }
  }
#else
  for (;;) {
    size_t rem_plus_one = (limit - len) + 1;
    size_t chunk = (rem_plus_one < 16384) ? rem_plus_one : 16384;
    if (!grow_read_buffer(&buf, &cap, len + chunk, hard_cap, out_status)) {
      free(buf);
      return moonbit_make_bytes_raw(0);
    }
    ssize_t n;
    do {
      n = read(STDIN_FILENO, buf + len, chunk);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
      int saved = errno;
      free(buf);
      map_errno_status(saved, out_status, MP_DETAIL_NONE);
      return moonbit_make_bytes_raw(0);
    }
    if (n == 0) {
      break;
    }
    len += (size_t)n;
    if (len > limit) {
      free(buf);
      set_status(out_status, MP_IO_TOO_LARGE, MP_DETAIL_NONE);
      return moonbit_make_bytes_raw(0);
    }
  }
#endif
  if (len > (size_t)INT32_MAX) {
    free(buf);
    set_status(out_status, MP_IO_TOO_LARGE, MP_DETAIL_NONE);
    return moonbit_make_bytes_raw(0);
  }
  moonbit_bytes_t result = make_bytes_copy(buf, len);
  free(buf);
  set_status(out_status, MP_IO_OK, MP_DETAIL_NONE);
  return result;
}

MOONBIT_FFI_EXPORT
moonbit_bytes_t *moonprql_read_file(
  moonbit_bytes_t path_bytes,
  int32_t max_bytes,
  int32_t *out_status
) {
  if (max_bytes < 0) {
    set_status(out_status, MP_IO_TOO_LARGE, MP_DETAIL_NONE);
    return make_read_pair_empty();
  }
  size_t limit = (size_t)max_bytes;
  size_t hard_cap = limit + 1;
  unsigned char *buf = NULL;
  size_t cap = 0;
  size_t len = 0;
  char ver_buf[256];
  ver_buf[0] = '\0';

#if defined(_WIN32)
  wchar_t *wpath = utf8_path_to_wide(path_bytes, out_status);
  if (wpath == NULL) {
    return make_read_pair_empty();
  }
  HANDLE h = CreateFileW(
    wpath,
    GENERIC_READ,
    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
    NULL,
    OPEN_EXISTING,
    FILE_ATTRIBUTE_NORMAL | FILE_FLAG_BACKUP_SEMANTICS,
    NULL
  );
  free(wpath);
  if (h == INVALID_HANDLE_VALUE) {
    map_winerr_status(GetLastError(), out_status, MP_DETAIL_NONE);
    return make_read_pair_empty();
  }
  DWORD ftype = GetFileType(h);
  if (ftype == FILE_TYPE_DISK) {
    BY_HANDLE_FILE_INFORMATION fi;
    if (GetFileInformationByHandle(h, &fi) &&
        (fi.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      CloseHandle(h);
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
      return make_read_pair_empty();
    }
  }
  for (;;) {
    size_t rem_plus_one = (limit - len) + 1;
    size_t chunk = (rem_plus_one < 16384) ? rem_plus_one : 16384;
    if (!grow_read_buffer(&buf, &cap, len + chunk, hard_cap, out_status)) {
      CloseHandle(h);
      free(buf);
      return make_read_pair_empty();
    }
    DWORD got = 0;
    BOOL ok = ReadFile(h, buf + len, (DWORD)chunk, &got, NULL);
    if (!ok) {
      DWORD err = GetLastError();
      if (err == ERROR_BROKEN_PIPE || err == ERROR_HANDLE_EOF) {
        break;
      }
      CloseHandle(h);
      free(buf);
      map_winerr_status(err, out_status, MP_DETAIL_NONE);
      return make_read_pair_empty();
    }
    if (got == 0) {
      break;
    }
    len += (size_t)got;
    if (len > limit) {
      CloseHandle(h);
      free(buf);
      set_status(out_status, MP_IO_TOO_LARGE, MP_DETAIL_NONE);
      return make_read_pair_empty();
    }
  }
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.after_read_eof_hook != NULL) {
    g_test_hooks.after_read_eof_hook(g_test_hooks.after_read_eof_ctx);
  }
#endif
  if (ftype == FILE_TYPE_DISK) {
    if (!format_win_version_token(h, buf, len, ver_buf)) {
      CloseHandle(h);
      free(buf);
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_METADATA_FAILED);
      return make_read_pair_empty();
    }
  }
  CloseHandle(h);
#else
  char *cpath = utf8_path_to_cstr(path_bytes, out_status);
  if (cpath == NULL) {
    return make_read_pair_empty();
  }
  int fd;
  do {
    fd = open(cpath, O_RDONLY | O_CLOEXEC);
  } while (fd < 0 && errno == EINTR);
  free(cpath);
  if (fd < 0) {
    map_errno_status(errno, out_status, MP_DETAIL_NONE);
    return make_read_pair_empty();
  }
  struct stat st;
  if (fstat(fd, &st) != 0) {
    int saved = errno;
    close(fd);
    map_errno_status(saved, out_status, MP_DETAIL_METADATA_FAILED);
    return make_read_pair_empty();
  }
  if (S_ISDIR(st.st_mode)) {
    close(fd);
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
    return make_read_pair_empty();
  }
  for (;;) {
    size_t rem_plus_one = (limit - len) + 1;
    size_t chunk = (rem_plus_one < 16384) ? rem_plus_one : 16384;
    if (!grow_read_buffer(&buf, &cap, len + chunk, hard_cap, out_status)) {
      close(fd);
      free(buf);
      return make_read_pair_empty();
    }
    ssize_t n;
    do {
      n = read(fd, buf + len, chunk);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
      int saved = errno;
      close(fd);
      free(buf);
      map_errno_status(saved, out_status, MP_DETAIL_NONE);
      return make_read_pair_empty();
    }
    if (n == 0) {
      break;
    }
    len += (size_t)n;
    if (len > limit) {
      close(fd);
      free(buf);
      set_status(out_status, MP_IO_TOO_LARGE, MP_DETAIL_NONE);
      return make_read_pair_empty();
    }
  }
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.after_read_eof_hook != NULL) {
    g_test_hooks.after_read_eof_hook(g_test_hooks.after_read_eof_ctx);
  }
#endif
  if (S_ISREG(st.st_mode)) {
    struct stat st_after;
    if (fstat(fd, &st_after) != 0 ||
        !format_posix_version_token(&st_after, buf, len, ver_buf)) {
      close(fd);
      free(buf);
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_METADATA_FAILED);
      return make_read_pair_empty();
    }
  }
  close(fd);
#endif

  if (len > (size_t)INT32_MAX) {
    free(buf);
    set_status(out_status, MP_IO_TOO_LARGE, MP_DETAIL_NONE);
    return make_read_pair_empty();
  }
  moonbit_bytes_t *pair = (moonbit_bytes_t *)moonbit_make_ref_array_raw(2);
  pair[0] = make_bytes_copy(buf, len);
  pair[1] = make_bytes_copy(ver_buf, strlen(ver_buf));
  free(buf);
  set_status(out_status, MP_IO_OK, MP_DETAIL_NONE);
  return pair;
}

/* ==================== Atomic Safe File Replacement ==================== */

#if defined(_WIN32)
static int write_all_win_handle(
  HANDLE h,
  const unsigned char *data,
  size_t len,
  int32_t *out_status
) {
  size_t off = 0;
  while (off < len) {
    size_t rem = len - off;
    DWORD chunk = (rem > 0x40000000u) ? 0x40000000u : (DWORD)rem;
    DWORD written = 0;
    if (!WriteFile(h, data + off, chunk, &written, NULL)) {
      map_winerr_status(GetLastError(), out_status, MP_DETAIL_WRITE_FAILED);
      return 0;
    }
    if (written == 0) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_WRITE_FAILED);
      return 0;
    }
    off += (size_t)written;
  }
  return 1;
}

static void delete_win_temp_handle_or_path(HANDLE *h_tmp, const wchar_t *tmp_wpath) {
  if (*h_tmp != INVALID_HANDLE_VALUE) {
    FILE_DISPOSITION_INFO di;
    di.DeleteFile = TRUE;
    (void)SetFileInformationByHandle(*h_tmp, FileDispositionInfo, &di, (DWORD)sizeof(di));
    CloseHandle(*h_tmp);
    *h_tmp = INVALID_HANDLE_VALUE;
  }
  if (tmp_wpath != NULL) {
    (void)DeleteFileW(tmp_wpath);
  }
}

static BOOL win_query_volume_acls(HANDLE h_dir, int *supports_acls_out) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.fail_vol_info_winerr != 0) {
    SetLastError((DWORD)g_test_hooks.fail_vol_info_winerr);
    return FALSE;
  }
#endif
  DWORD vol_flags = 0;
  if (!GetVolumeInformationByHandleW(h_dir, NULL, 0, NULL, NULL, &vol_flags, NULL, 0)) {
    return FALSE;
  }
  *supports_acls_out = ((vol_flags & FILE_PERSISTENT_ACLS) != 0);
  return TRUE;
}

static BOOL win_flush_file_strict(HANDLE h) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.fail_flush_errno_or_winerr != 0) {
    SetLastError((DWORD)g_test_hooks.fail_flush_errno_or_winerr);
    return FALSE;
  }
#endif
  return FlushFileBuffers(h);
}

static BOOL win_rename_ex(
  HANDLE h_tmp,
  const wchar_t *target_full_path,
  int replace_existing
) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.force_win_rename_fallback) {
    SetLastError(ERROR_NOT_SUPPORTED);
    return FALSE;
  }
  if (g_test_hooks.fail_replace_errno_or_winerr != 0) {
    SetLastError((DWORD)g_test_hooks.fail_replace_errno_or_winerr);
    return FALSE;
  }
#endif
  size_t name_chars = wcslen(target_full_path);
  size_t name_bytes = name_chars * sizeof(WCHAR);
  size_t info_size = offsetof(MP_FILE_RENAME_INFO_EX, FileName) + name_bytes + sizeof(WCHAR);
  MP_FILE_RENAME_INFO_EX *ri = (MP_FILE_RENAME_INFO_EX *)calloc(1, info_size);
  if (ri == NULL) {
    SetLastError(ERROR_OUTOFMEMORY);
    return FALSE;
  }
  ri->Flags = replace_existing
                ? (FILE_RENAME_FLAG_REPLACE_IF_EXISTS | FILE_RENAME_FLAG_POSIX_SEMANTICS)
                : 0u;
  ri->RootDirectory = NULL;
  ri->FileNameLength = (DWORD)name_bytes;
  memcpy(ri->FileName, target_full_path, name_bytes);
  ri->FileName[name_chars] = L'\0';
  BOOL ok = SetFileInformationByHandle(
    h_tmp,
    MP_FILE_RENAME_INFO_EX_CLASS,
    ri,
    (DWORD)info_size
  );
  DWORD saved = ok ? 0 : GetLastError();
  free(ri);
  if (!ok) {
    SetLastError(saved);
  }
  return ok;
}

static BOOL win_move_fallback(
  const wchar_t *tmp_wpath,
  const wchar_t *target_wpath,
  int replace_existing
) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  g_test_hooks.used_win_fallback = 1;
  if (g_test_hooks.fail_replace_errno_or_winerr != 0) {
    SetLastError((DWORD)g_test_hooks.fail_replace_errno_or_winerr);
    return FALSE;
  }
#endif
  DWORD flags = replace_existing ? MOVEFILE_REPLACE_EXISTING : 0u;
  return MoveFileExW(tmp_wpath, target_wpath, flags);
}
#else
static int write_all_posix_fd(
  int fd,
  const unsigned char *data,
  size_t len,
  int32_t *out_status
) {
  size_t off = 0;
  while (off < len) {
    ssize_t n;
    do {
      n = write(fd, data + off, len - off);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
      map_errno_status(errno, out_status, MP_DETAIL_WRITE_FAILED);
      return 0;
    }
    if (n == 0) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_WRITE_FAILED);
      return 0;
    }
    off += (size_t)n;
  }
  return 1;
}

#if defined(__linux__)
static uint16_t read_le16(const unsigned char *p) {
  return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t read_le32(const unsigned char *p) {
  return (uint32_t)p[0] |
         ((uint32_t)p[1] << 8) |
         ((uint32_t)p[2] << 16) |
         ((uint32_t)p[3] << 24);
}

static void write_le16(unsigned char *p, uint16_t v) {
  p[0] = (unsigned char)(v & 0xffu);
  p[1] = (unsigned char)((v >> 8) & 0xffu);
}

/*
 * Derive the POSIX.1e access ACL for a brand-new file created with mode 0666
 * inside a directory carrying `system.posix_acl_default` (per Linux acl(5) /
 * posix_acl_create: umask is bypassed when a default ACL exists, and only the
 * default ACL intersected with 0666 applies).
 */
static int linux_derive_access_acl_from_default(
  unsigned char *buf,
  ssize_t len,
  uint16_t create_mode
) {
  if (len < 4 || ((size_t)(len - 4) % 8u) != 0) {
    return 0;
  }
  if (read_le32(buf) != 2u) {
    return 0;
  }
  size_t count = (size_t)(len - 4) / 8u;
  int has_mask = 0;
  for (size_t i = 0; i < count; ++i) {
    unsigned char *ent = buf + 4 + i * 8;
    if (read_le16(ent) == 0x0010u) {
      has_mask = 1;
      break;
    }
  }
  uint16_t u_bits = (uint16_t)((create_mode >> 6) & 7u);
  uint16_t g_bits = (uint16_t)((create_mode >> 3) & 7u);
  uint16_t o_bits = (uint16_t)(create_mode & 7u);
  for (size_t i = 0; i < count; ++i) {
    unsigned char *ent = buf + 4 + i * 8;
    uint16_t tag = read_le16(ent);
    uint16_t perm = read_le16(ent + 2);
    if (tag == 0x0001u) {
      write_le16(ent + 2, (uint16_t)(perm & u_bits));
    } else if (tag == 0x0010u) {
      write_le16(ent + 2, (uint16_t)(perm & g_bits));
    } else if (tag == 0x0004u && !has_mask) {
      write_le16(ent + 2, (uint16_t)(perm & g_bits));
    } else if (tag == 0x0020u) {
      write_le16(ent + 2, (uint16_t)(perm & o_bits));
    }
  }
  return 1;
}
#endif

#if defined(__APPLE__)
/* Derive the exact file-inherited ACL from parent dir_fd mirroring XNU
 * kauth_acl_inherit(dvp, initial=NULL, isdir=0): keep entries carrying
 * ACL_ENTRY_FILE_INHERIT, set ACL_ENTRY_INHERITED, and strip all inheritance
 * control flags since regular files are not containers. */
static int macos_derive_file_inherited_acl(
  int dir_fd,
  acl_t *out_acl,
  int32_t *out_status
) {
  *out_acl = NULL;
  acl_t dir_acl = acl_get_fd_np(dir_fd, ACL_TYPE_EXTENDED);
  if (dir_acl == NULL) {
    if (errno == ENOENT || errno == ENOTSUP || errno == EOPNOTSUPP) {
      return 1;
    }
    map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
    return 0;
  }

  acl_t derived = NULL;
  acl_entry_t src = NULL;
  while (acl_get_entry(dir_acl, src == NULL ? ACL_FIRST_ENTRY : ACL_NEXT_ENTRY, &src) == 0) {
    acl_flagset_t sf = NULL;
    if (acl_get_flagset_np(src, &sf) != 0) {
      int saved = errno;
      if (derived != NULL) {
        acl_free(derived);
      }
      acl_free(dir_acl);
      map_errno_status(saved, out_status, MP_DETAIL_ACL_FAILED);
      return 0;
    }
    if (acl_get_flag_np(sf, ACL_ENTRY_FILE_INHERIT) != 1) {
      continue;
    }
    if (derived == NULL) {
      derived = acl_init(4);
      if (derived == NULL) {
        acl_free(dir_acl);
        set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
        return 0;
      }
    }
    acl_entry_t dst = NULL;
    acl_flagset_t df = NULL;
    if (acl_create_entry(&derived, &dst) != 0 ||
        acl_copy_entry(dst, src) != 0 ||
        acl_get_flagset_np(dst, &df) != 0 ||
        acl_add_flag_np(df, ACL_ENTRY_INHERITED) != 0 ||
        acl_delete_flag_np(df, ACL_ENTRY_ONLY_INHERIT) != 0 ||
        acl_delete_flag_np(df, ACL_ENTRY_FILE_INHERIT) != 0 ||
        acl_delete_flag_np(df, ACL_ENTRY_DIRECTORY_INHERIT) != 0 ||
        acl_delete_flag_np(df, ACL_ENTRY_LIMIT_INHERIT) != 0) {
      int saved = errno;
      acl_free(derived);
      acl_free(dir_acl);
      map_errno_status(saved, out_status, MP_DETAIL_ACL_FAILED);
      return 0;
    }
  }

  acl_free(dir_acl);
  *out_acl = derived;
  return 1;
}

/* Create a strictly private temp file inside pinned dir_fd on macOS.
 * When the volume supports extended security (APFS/HFS+), use openx_np with
 * FILESEC_MODE=0600 and an empty FILESEC_ACL carrying ACL_FLAG_NO_INHERIT so
 * XNU's kauth_acl_inherit skips parent ACL inheritance atomically at inode
 * creation time (eliminating any create-to-strip race window). */
static int macos_create_private_tmp_file(
  int dir_fd,
  int use_ext_sec,
  char *tmp_name,
  size_t tmp_name_cap,
  int *out_fd,
  int32_t *out_status
) {
  *out_fd = -1;
  if (!use_ext_sec) {
    for (int attempt = 0; attempt < 64; ++attempt) {
      uint64_t seq = ++g_tmp_seq;
      int tlen = snprintf(
        tmp_name,
        tmp_name_cap,
        ".moonprql.tmp.%ld.%llu",
        (long)getpid(),
        (unsigned long long)seq
      );
      if (tlen <= 0 || (size_t)tlen >= tmp_name_cap) {
        set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
        return 0;
      }
      int fd;
      do {
        fd = openat(dir_fd, tmp_name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, (mode_t)0600);
      } while (fd < 0 && errno == EINTR);
      if (fd >= 0) {
        *out_fd = fd;
        return 1;
      }
      if (errno != EEXIST) {
        map_errno_status(errno, out_status, MP_DETAIL_WRITE_FAILED);
        return 0;
      }
    }
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_WRITE_FAILED);
    return 0;
  }

  acl_t no_inherit_acl = acl_init(0);
  if (no_inherit_acl == NULL) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    return 0;
  }
  acl_flagset_t aflags = NULL;
  if (acl_get_flagset_np((void *)no_inherit_acl, &aflags) != 0 ||
      acl_add_flag_np(aflags, ACL_FLAG_NO_INHERIT) != 0) {
    int saved = errno;
    acl_free(no_inherit_acl);
    map_errno_status(saved, out_status, MP_DETAIL_ACL_FAILED);
    return 0;
  }
  filesec_t fsec = filesec_init();
  if (fsec == NULL) {
    acl_free(no_inherit_acl);
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    return 0;
  }
  mode_t m0600 = (mode_t)0600;
  if (filesec_set_property(fsec, FILESEC_MODE, &m0600) != 0 ||
      filesec_set_property(fsec, FILESEC_ACL, &no_inherit_acl) != 0) {
    int saved = errno;
    filesec_free(fsec);
    acl_free(no_inherit_acl);
    map_errno_status(saved, out_status, MP_DETAIL_ACL_FAILED);
    return 0;
  }

  int saved_cwd_fd = -1;
#ifdef O_SEARCH
  saved_cwd_fd = open(".", O_SEARCH | O_DIRECTORY | O_CLOEXEC);
#endif
  if (saved_cwd_fd < 0) {
    saved_cwd_fd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  }
  if (saved_cwd_fd < 0) {
    int saved = errno;
    filesec_free(fsec);
    acl_free(no_inherit_acl);
    map_errno_status(saved, out_status, MP_DETAIL_WRITE_FAILED);
    return 0;
  }
  if (fchdir(dir_fd) != 0) {
    int saved = errno;
    close(saved_cwd_fd);
    filesec_free(fsec);
    acl_free(no_inherit_acl);
    map_errno_status(saved, out_status, MP_DETAIL_WRITE_FAILED);
    return 0;
  }

  int fd = -1;
  int open_err = EEXIST;
  int name_oom = 0;
  for (int attempt = 0; attempt < 64; ++attempt) {
    uint64_t seq = ++g_tmp_seq;
    int tlen = snprintf(
      tmp_name,
      tmp_name_cap,
      ".moonprql.tmp.%ld.%llu",
      (long)getpid(),
      (unsigned long long)seq
    );
    if (tlen <= 0 || (size_t)tlen >= tmp_name_cap) {
      name_oom = 1;
      break;
    }
    do {
      fd = openx_np(tmp_name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, fsec);
    } while (fd < 0 && errno == EINTR);
    if (fd >= 0) {
      break;
    }
    open_err = errno;
    if (open_err != EEXIST) {
      break;
    }
  }

  int restore_rc = fchdir(saved_cwd_fd);
  int restore_err = errno;
  close(saved_cwd_fd);
  filesec_free(fsec);
  acl_free(no_inherit_acl);

  if (restore_rc != 0) {
    if (fd >= 0) {
      close(fd);
      (void)unlinkat(dir_fd, tmp_name, 0);
    }
    map_errno_status(restore_err, out_status, MP_DETAIL_WRITE_FAILED);
    return 0;
  }
  if (name_oom) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    return 0;
  }
  if (fd < 0) {
    if (open_err == EEXIST) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_WRITE_FAILED);
    } else {
      map_errno_status(open_err, out_status, MP_DETAIL_WRITE_FAILED);
    }
    return 0;
  }
  *out_fd = fd;
  return 1;
}

/* Atomically apply final BSD mode and target ACL (or strip the temporary empty
 * ACL via _FILESEC_REMOVE_ACL when no ACL should remain) in one syscall. */
static int macos_apply_final_mode_and_acl(
  int fd,
  int use_ext_sec,
  mode_t final_mode,
  acl_t target_acl,
  int32_t *out_status
) {
  if (!use_ext_sec) {
    if (fchmod(fd, final_mode) != 0) {
      map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
      return 0;
    }
    return 1;
  }
  filesec_t fsec = filesec_init();
  if (fsec == NULL) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    return 0;
  }
  const void *acl_prop = (target_acl != NULL) ? (const void *)&target_acl : (const void *)_FILESEC_REMOVE_ACL;
  if (filesec_set_property(fsec, FILESEC_MODE, &final_mode) != 0 ||
      filesec_set_property(fsec, FILESEC_ACL, acl_prop) != 0) {
    int saved = errno;
    filesec_free(fsec);
    map_errno_status(saved, out_status, MP_DETAIL_ACL_FAILED);
    return 0;
  }
  int rc = fchmodx_np(fd, fsec);
  int saved = errno;
  filesec_free(fsec);
  if (rc != 0) {
    map_errno_status(saved, out_status, MP_DETAIL_ACL_FAILED);
    return 0;
  }
  return 1;
}
#endif

static int posix_strip_inherited_acl(int fd, int32_t *out_status) {
#if defined(__linux__)
  if (fremovexattr(fd, "system.posix_acl_access") != 0 &&
      errno != ENODATA && errno != ENOTSUP && errno != EOPNOTSUPP) {
    map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
    return 0;
  }
  return 1;
#else
  (void)fd;
  (void)out_status;
  return 1;
#endif
}

static int posix_fsync_strict(int fd) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.fail_flush_errno_or_winerr != 0) {
    errno = g_test_hooks.fail_flush_errno_or_winerr;
    return -1;
  }
#endif
  int rc;
  do {
    rc = fsync(fd);
  } while (rc != 0 && errno == EINTR);
  return rc;
}

static int posix_renameat_checked(int dir_fd, const char *tmp_name, const char *leaf_name) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.fail_replace_errno_or_winerr != 0) {
    errno = g_test_hooks.fail_replace_errno_or_winerr;
    return -1;
  }
#endif
  return renameat(dir_fd, tmp_name, dir_fd, leaf_name);
}

/*
 * Atomic non-overwriting creation for brand-new POSIX files:
 * - Linux: prefer renameat2(RENAME_NOREPLACE) (works on ext4/xfs/btrfs/tmpfs/exFAT/FAT32),
 *   falling back to linkat(2) if the kernel/FS lacks RENAME_NOREPLACE.
 * - macOS: prefer renameatx_np(RENAME_EXCL) (works on APFS/HFS+/exFAT/FAT32),
 *   falling back to linkat(2) if unsupported.
 * - Returns 0 on success (setting *unlinked_tmp = 1 if rename consumed tmp_name,
 *   or 0 if linkat left tmp_name to be unlinked), or -1 with errno set.
 */
static int posix_commit_new_exclusive(
  int dir_fd,
  const char *tmp_name,
  const char *leaf_name,
  int *unlinked_tmp
) {
  *unlinked_tmp = 0;
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.fail_replace_errno_or_winerr != 0) {
    errno = g_test_hooks.fail_replace_errno_or_winerr;
    return -1;
  }
#endif

#if defined(__linux__) && defined(SYS_renameat2)
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (!g_test_hooks.force_posix_linkat_fallback)
#endif
  {
    long r = syscall(SYS_renameat2, dir_fd, tmp_name, dir_fd, leaf_name, (unsigned int)RENAME_NOREPLACE);
    if (r == 0) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
      g_test_hooks.used_posix_renameat2 = 1;
#endif
      *unlinked_tmp = 1;
      return 0;
    }
    if (errno != ENOSYS && errno != EINVAL && errno != ENOTSUP && errno != EOPNOTSUPP) {
      return -1;
    }
  }
#elif defined(__APPLE__) && defined(RENAME_EXCL)
#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (!g_test_hooks.force_posix_linkat_fallback)
#endif
  {
    if (renameatx_np(dir_fd, tmp_name, dir_fd, leaf_name, RENAME_EXCL) == 0) {
      *unlinked_tmp = 1;
      return 0;
    }
    if (errno != ENOTSUP && errno != EINVAL) {
      return -1;
    }
  }
#endif
  return linkat(dir_fd, tmp_name, dir_fd, leaf_name, 0);
}
#endif

MOONBIT_FFI_EXPORT
int32_t moonprql_write_file(
  moonbit_bytes_t path_bytes,
  moonbit_bytes_t content_bytes,
  moonbit_bytes_t expected_version_bytes,
  int32_t *out_status
) {
  set_status(out_status, MP_IO_OK, MP_DETAIL_NONE);
  const unsigned char *data = (const unsigned char *)content_bytes;
  size_t data_len = (size_t)Moonbit_array_length(content_bytes);
  int has_expected_version = (Moonbit_array_length(expected_version_bytes) > 0);

#if defined(_WIN32)
  wchar_t *wpath = utf8_path_to_wide(path_bytes, out_status);
  if (wpath == NULL) {
    return out_status[0];
  }

  wchar_t *resolved_wpath = NULL;
  wchar_t *parent_wpath = NULL;
  wchar_t *leaf_wpath = NULL;
  wchar_t *dir_final = NULL;
  wchar_t *target_in_dir = NULL;
  wchar_t *tmp_wpath = NULL;
  HANDLE h_dir = INVALID_HANDLE_VALUE;
  HANDLE h_orig = INVALID_HANDLE_VALUE;
  HANDLE h_tmp = INVALID_HANDLE_VALUE;
  PSECURITY_DESCRIPTOR orig_sd = NULL;
  PACL orig_dacl = NULL;
  SECURITY_DESCRIPTOR_CONTROL orig_sd_ctrl = 0;
  int have_orig_dacl = 0;
  BY_HANDLE_FILE_INFORMATION orig_fi;
  memset(&orig_fi, 0, sizeof(orig_fi));
  DWORD orig_attrs = FILE_ATTRIBUTE_NORMAL;
  int target_exists = 0;
  int is_direct_device = 0;
  MpAdvapi advapi;
  memset(&advapi, 0, sizeof(advapi));
  MpOwnerOnlySd owner_sd;
  memset(&owner_sd, 0, sizeof(owner_sd));
  int have_owner_sd = 0;

  DWORD attrs = GetFileAttributesW(wpath);
  if (attrs != INVALID_FILE_ATTRIBUTES) {
    if ((attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
      HANDLE h_target = CreateFileW(
        wpath,
        FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,
        NULL
      );
      if (h_target == INVALID_HANDLE_VALUE) {
        DWORD err = GetLastError();
        if (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) {
          set_status(out_status, MP_IO_FAILURE, MP_DETAIL_DANGLING_LINK);
        } else {
          map_winerr_status(err, out_status, MP_DETAIL_NONE);
        }
        goto win_cleanup;
      }
      DWORD ftype = GetFileType(h_target);
      if (ftype == FILE_TYPE_CHAR || ftype == FILE_TYPE_PIPE) {
        is_direct_device = 1;
        CloseHandle(h_target);
      } else {
        BY_HANDLE_FILE_INFORMATION fi;
        if (GetFileInformationByHandle(h_target, &fi) &&
            (fi.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
          CloseHandle(h_target);
          set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
          goto win_cleanup;
        }
        resolved_wpath = resolve_win_final_path(h_target, out_status);
        CloseHandle(h_target);
        if (resolved_wpath == NULL) {
          goto win_cleanup;
        }
      }
    } else if ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
      goto win_cleanup;
    } else {
      HANDLE h_check = CreateFileW(
        wpath,
        0,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        0,
        NULL
      );
      if (h_check != INVALID_HANDLE_VALUE) {
        DWORD ftype = GetFileType(h_check);
        if (ftype == FILE_TYPE_CHAR || ftype == FILE_TYPE_PIPE) {
          is_direct_device = 1;
        }
        CloseHandle(h_check);
      }
      if (!is_direct_device) {
        resolved_wpath = resolve_win_full_path(wpath, out_status);
        if (resolved_wpath == NULL) {
          goto win_cleanup;
        }
      }
    }
  } else {
    DWORD err = GetLastError();
    if (err == ERROR_ACCESS_DENIED) {
      set_status(out_status, MP_IO_PERMISSION_DENIED, MP_DETAIL_NONE);
      goto win_cleanup;
    }
    resolved_wpath = resolve_win_full_path(wpath, out_status);
    if (resolved_wpath == NULL) {
      goto win_cleanup;
    }
  }

  if (is_direct_device) {
    if (has_expected_version) {
      set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
      goto win_cleanup;
    }
    HANDLE h_dev = CreateFileW(
      wpath,
      GENERIC_WRITE,
      FILE_SHARE_READ | FILE_SHARE_WRITE,
      NULL,
      OPEN_EXISTING,
      FILE_ATTRIBUTE_NORMAL,
      NULL
    );
    if (h_dev == INVALID_HANDLE_VALUE) {
      map_winerr_status(GetLastError(), out_status, MP_DETAIL_WRITE_FAILED);
    } else {
      DWORD dev_type = GetFileType(h_dev);
      if (dev_type != FILE_TYPE_CHAR && dev_type != FILE_TYPE_PIPE) {
        CloseHandle(h_dev);
        set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
      } else if (write_all_win_handle(h_dev, data, data_len, out_status)) {
        if (!CloseHandle(h_dev)) {
          map_winerr_status(GetLastError(), out_status, MP_DETAIL_WRITE_FAILED);
        }
      } else {
        CloseHandle(h_dev);
      }
    }
    goto win_cleanup;
  }

  if (!split_win_parent_and_leaf(resolved_wpath, &parent_wpath, &leaf_wpath, out_status)) {
    goto win_cleanup;
  }

  h_dir = CreateFileW(
    parent_wpath,
    FILE_LIST_DIRECTORY | FILE_ADD_FILE,
    FILE_SHARE_READ | FILE_SHARE_WRITE,
    NULL,
    OPEN_EXISTING,
    FILE_FLAG_BACKUP_SEMANTICS,
    NULL
  );
  if (h_dir == INVALID_HANDLE_VALUE && GetLastError() == ERROR_SHARING_VIOLATION) {
    h_dir = CreateFileW(
      parent_wpath,
      FILE_LIST_DIRECTORY | FILE_ADD_FILE,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      NULL,
      OPEN_EXISTING,
      FILE_FLAG_BACKUP_SEMANTICS,
      NULL
    );
  }
  if (h_dir == INVALID_HANDLE_VALUE) {
    map_winerr_status(GetLastError(), out_status, MP_DETAIL_NONE);
    goto win_cleanup;
  }

  dir_final = resolve_win_final_path(h_dir, out_status);
  if (dir_final == NULL) {
    goto win_cleanup;
  }
  target_in_dir = join_win_dir_and_name(dir_final, leaf_wpath);
  if (target_in_dir == NULL) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
    goto win_cleanup;
  }

  int supports_acls = 0;
  if (!win_query_volume_acls(h_dir, &supports_acls)) {
    map_winerr_status(GetLastError(), out_status, MP_DETAIL_ACL_FAILED);
    goto win_cleanup;
  }

  h_orig = CreateFileW(
    target_in_dir,
    FILE_READ_ATTRIBUTES | FILE_READ_DATA | READ_CONTROL,
    FILE_SHARE_READ,
    NULL,
    OPEN_EXISTING,
    FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
    NULL
  );
  if (h_orig != INVALID_HANDLE_VALUE) {
    if (!GetFileInformationByHandle(h_orig, &orig_fi)) {
      map_winerr_status(GetLastError(), out_status, MP_DETAIL_NONE);
      goto win_cleanup;
    }
    if ((orig_fi.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
      set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_SYMLINK_SWAP);
      goto win_cleanup;
    }
    if ((orig_fi.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
      goto win_cleanup;
    }
    if ((orig_fi.dwFileAttributes & FILE_ATTRIBUTE_READONLY) != 0) {
      set_status(out_status, MP_IO_PERMISSION_DENIED, MP_DETAIL_REPLACE_FAILED);
      goto win_cleanup;
    }
    if (has_expected_version) {
      if (!verify_win_handle_version_bounded(h_orig, expected_version_bytes)) {
        set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
        goto win_cleanup;
      }
    }
    orig_attrs = orig_fi.dwFileAttributes;
    target_exists = 1;
  } else {
    DWORD err = GetLastError();
    if (err == ERROR_FILE_NOT_FOUND) {
      if (has_expected_version) {
        set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
        goto win_cleanup;
      }
      target_exists = 0;
    } else {
      map_winerr_status(err, out_status, MP_DETAIL_REPLACE_FAILED);
      goto win_cleanup;
    }
  }

  if (supports_acls) {
    if (!load_advapi(&advapi) || !build_owner_only_sd(&advapi, &owner_sd)) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
      goto win_cleanup;
    }
    have_owner_sd = 1;
    if (target_exists) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
      if (g_test_hooks.fail_get_acl) {
        set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
        goto win_cleanup;
      }
#endif
      DWORD sec_rc = advapi.GetSecurityInfo(
        h_orig,
        SE_FILE_OBJECT,
        DACL_SECURITY_INFORMATION,
        NULL,
        NULL,
        &orig_dacl,
        NULL,
        &orig_sd
      );
      if (sec_rc != ERROR_SUCCESS || orig_sd == NULL) {
        set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
        goto win_cleanup;
      }
      DWORD rev = 0;
      if (!advapi.GetSecurityDescriptorControl(orig_sd, &orig_sd_ctrl, &rev)) {
        set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
        goto win_cleanup;
      }
      have_orig_dacl = 1;
    }
  }

  SECURITY_ATTRIBUTES sa;
  SECURITY_ATTRIBUTES *sa_ptr = NULL;
  if (have_owner_sd) {
    memset(&sa, 0, sizeof(sa));
    sa.nLength = (DWORD)sizeof(sa);
    sa.lpSecurityDescriptor = &owner_sd.sd;
    sa.bInheritHandle = FALSE;
    sa_ptr = &sa;
  }

  for (int attempt = 0; attempt < 64; ++attempt) {
    uint64_t seq = (++g_tmp_seq) ^ ((uint64_t)GetTickCount64() << 16);
    free(tmp_wpath);
    tmp_wpath = build_win_short_temp_path(dir_final, seq);
    if (tmp_wpath == NULL) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
      goto win_cleanup;
    }
    h_tmp = CreateFileW(
      tmp_wpath,
      GENERIC_WRITE | WRITE_DAC | DELETE,
      0,
      sa_ptr,
      CREATE_NEW,
      FILE_ATTRIBUTE_NORMAL,
      NULL
    );
    if (h_tmp != INVALID_HANDLE_VALUE) {
      break;
    }
    DWORD err = GetLastError();
    if (err != ERROR_FILE_EXISTS) {
      map_winerr_status(err, out_status, MP_DETAIL_WRITE_FAILED);
      goto win_cleanup;
    }
  }
  if (h_tmp == INVALID_HANDLE_VALUE) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_WRITE_FAILED);
    goto win_cleanup;
  }

  if (!write_all_win_handle(h_tmp, data, data_len, out_status)) {
    delete_win_temp_handle_or_path(&h_tmp, tmp_wpath);
    goto win_cleanup;
  }

  if (supports_acls) {
    DWORD set_rc = ERROR_SUCCESS;
#if defined(MOONPRQL_IO_BRIDGE_TEST)
    if (g_test_hooks.fail_set_acl) {
      set_rc = ERROR_ACCESS_DENIED;
    } else
#endif
    if (target_exists && have_orig_dacl) {
      SECURITY_INFORMATION si = DACL_SECURITY_INFORMATION |
        ((orig_sd_ctrl & SE_DACL_PROTECTED) != 0
           ? PROTECTED_DACL_SECURITY_INFORMATION
           : UNPROTECTED_DACL_SECURITY_INFORMATION);
      set_rc = advapi.SetSecurityInfo(
        h_tmp,
        SE_FILE_OBJECT,
        si,
        NULL,
        NULL,
        orig_dacl,
        NULL
      );
    } else if (!target_exists && have_owner_sd) {
      set_rc = advapi.SetSecurityInfo(
        h_tmp,
        SE_FILE_OBJECT,
        DACL_SECURITY_INFORMATION | UNPROTECTED_DACL_SECURITY_INFORMATION,
        NULL,
        NULL,
        owner_sd.dacl,
        NULL
      );
    }
    if (set_rc != ERROR_SUCCESS) {
      delete_win_temp_handle_or_path(&h_tmp, tmp_wpath);
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
      goto win_cleanup;
    }
  }

  if (target_exists) {
    DWORD keep_mask = FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM |
                      FILE_ATTRIBUTE_ARCHIVE | FILE_ATTRIBUTE_NOT_CONTENT_INDEXED;
    DWORD preserved = orig_attrs & keep_mask;
    if (preserved != 0) {
      FILE_BASIC_INFO fbi;
      memset(&fbi, 0, sizeof(fbi));
      fbi.FileAttributes = preserved;
      (void)SetFileInformationByHandle(h_tmp, FileBasicInfo, &fbi, (DWORD)sizeof(fbi));
    }
  }

  if (!win_flush_file_strict(h_tmp)) {
    DWORD err = GetLastError();
    delete_win_temp_handle_or_path(&h_tmp, tmp_wpath);
    map_winerr_status(err, out_status, MP_DETAIL_FLUSH_FAILED);
    goto win_cleanup;
  }

#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.before_commit_hook != NULL) {
    g_test_hooks.before_commit_hook(g_test_hooks.before_commit_ctx);
  }
#endif

  if (h_orig != INVALID_HANDLE_VALUE) {
    CloseHandle(h_orig);
    h_orig = INVALID_HANDLE_VALUE;
  }

#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.after_check_hook != NULL) {
    g_test_hooks.after_check_hook(g_test_hooks.after_check_ctx);
  }
#endif

  if (win_rename_ex(h_tmp, target_in_dir, target_exists)) {
    if (!CloseHandle(h_tmp)) {
      h_tmp = INVALID_HANDLE_VALUE;
      map_winerr_status(GetLastError(), out_status, MP_DETAIL_WRITE_FAILED);
      goto win_cleanup;
    }
    h_tmp = INVALID_HANDLE_VALUE;
  } else {
    DWORD rename_err = GetLastError();
    if (!target_exists && rename_err == ERROR_ALREADY_EXISTS) {
      delete_win_temp_handle_or_path(&h_tmp, tmp_wpath);
      set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
      goto win_cleanup;
    }
    if (rename_err == ERROR_INVALID_PARAMETER ||
        rename_err == ERROR_NOT_SUPPORTED ||
        rename_err == ERROR_INVALID_FUNCTION) {
      if (!CloseHandle(h_tmp)) {
        DWORD close_err = GetLastError();
        h_tmp = INVALID_HANDLE_VALUE;
        (void)DeleteFileW(tmp_wpath);
        map_winerr_status(close_err, out_status, MP_DETAIL_WRITE_FAILED);
        goto win_cleanup;
      }
      h_tmp = INVALID_HANDLE_VALUE;

#if defined(MOONPRQL_IO_BRIDGE_TEST)
      if (g_test_hooks.after_win_primary_fail_hook != NULL) {
        g_test_hooks.after_win_primary_fail_hook(g_test_hooks.after_win_primary_fail_ctx);
      }
#endif

      /* Re-open destination leaf with FILE_SHARE_READ + FILE_FLAG_OPEN_REPARSE_POINT
       * and re-verify identity & bounded version before falling back to MoveFileExW. */
      if (target_exists) {
        HANDLE h_recheck = CreateFileW(
          target_in_dir,
          FILE_READ_ATTRIBUTES | FILE_READ_DATA,
          FILE_SHARE_READ,
          NULL,
          OPEN_EXISTING,
          FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
          NULL
        );
        if (h_recheck == INVALID_HANDLE_VALUE) {
          DWORD rerr = GetLastError();
          (void)DeleteFileW(tmp_wpath);
          if (rerr == ERROR_FILE_NOT_FOUND) {
            set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
          } else {
            map_winerr_status(rerr, out_status, MP_DETAIL_REPLACE_FAILED);
          }
          goto win_cleanup;
        }
        BY_HANDLE_FILE_INFORMATION rfi;
        int ok_recheck = GetFileInformationByHandle(h_recheck, &rfi);
        if (!ok_recheck) {
          DWORD rerr = GetLastError();
          CloseHandle(h_recheck);
          (void)DeleteFileW(tmp_wpath);
          map_winerr_status(rerr, out_status, MP_DETAIL_REPLACE_FAILED);
          goto win_cleanup;
        }
        if ((rfi.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
          CloseHandle(h_recheck);
          (void)DeleteFileW(tmp_wpath);
          set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_SYMLINK_SWAP);
          goto win_cleanup;
        }
        if ((rfi.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
          CloseHandle(h_recheck);
          (void)DeleteFileW(tmp_wpath);
          set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
          goto win_cleanup;
        }
        if ((rfi.dwFileAttributes & FILE_ATTRIBUTE_READONLY) != 0) {
          CloseHandle(h_recheck);
          (void)DeleteFileW(tmp_wpath);
          set_status(out_status, MP_IO_PERMISSION_DENIED, MP_DETAIL_REPLACE_FAILED);
          goto win_cleanup;
        }
        int same_id = (rfi.dwVolumeSerialNumber == orig_fi.dwVolumeSerialNumber &&
                       rfi.nFileIndexHigh == orig_fi.nFileIndexHigh &&
                       rfi.nFileIndexLow == orig_fi.nFileIndexLow &&
                       rfi.nFileSizeHigh == orig_fi.nFileSizeHigh &&
                       rfi.nFileSizeLow == orig_fi.nFileSizeLow &&
                       rfi.ftLastWriteTime.dwHighDateTime == orig_fi.ftLastWriteTime.dwHighDateTime &&
                       rfi.ftLastWriteTime.dwLowDateTime == orig_fi.ftLastWriteTime.dwLowDateTime);
        if (!same_id ||
            (has_expected_version &&
             !verify_win_handle_version_bounded(h_recheck, expected_version_bytes))) {
          CloseHandle(h_recheck);
          (void)DeleteFileW(tmp_wpath);
          set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
          goto win_cleanup;
        }
        /* Defer releasing h_recheck protection until immediately before MoveFileExW. */
        CloseHandle(h_recheck);
      }

      if (!win_move_fallback(tmp_wpath, target_in_dir, target_exists)) {
        DWORD move_err = GetLastError();
        (void)DeleteFileW(tmp_wpath);
        if (!target_exists && move_err == ERROR_ALREADY_EXISTS) {
          set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
        } else {
          map_winerr_status(move_err, out_status, MP_DETAIL_REPLACE_FAILED);
        }
        goto win_cleanup;
      }
    } else {
      delete_win_temp_handle_or_path(&h_tmp, tmp_wpath);
      map_winerr_status(rename_err, out_status, MP_DETAIL_REPLACE_FAILED);
      goto win_cleanup;
    }
  }

win_cleanup:
  if (h_tmp != INVALID_HANDLE_VALUE) {
    CloseHandle(h_tmp);
  }
  if (h_orig != INVALID_HANDLE_VALUE) {
    CloseHandle(h_orig);
  }
  if (h_dir != INVALID_HANDLE_VALUE) {
    CloseHandle(h_dir);
  }
  if (orig_sd != NULL) {
    LocalFree(orig_sd);
  }
  free_owner_only_sd(&owner_sd);
  unload_advapi(&advapi);
  free(tmp_wpath);
  free(target_in_dir);
  free(dir_final);
  free(leaf_wpath);
  free(parent_wpath);
  free(resolved_wpath);
  free(wpath);
  return out_status[0];
#else
  char *cpath = utf8_path_to_cstr(path_bytes, out_status);
  if (cpath == NULL) {
    return out_status[0];
  }
  char *resolved_path = NULL;
  char *parent_dir = NULL;
  char *leaf_name = NULL;
  int dir_fd = -1;
  int orig_fd = -1;
  int tmp_fd = -1;
  char tmp_name[96];
  int have_tmp_file = 0;
  int target_exists = 0;
  int is_direct_device = 0;
  struct stat dev_st;
  memset(&dev_st, 0, sizeof(dev_st));
  struct stat orig_st;
  memset(&orig_st, 0, sizeof(orig_st));
#if defined(__linux__)
  unsigned char *orig_acl_buf = NULL;
  ssize_t orig_acl_len = 0;
  unsigned char *dir_def_acl_buf = NULL;
  ssize_t dir_def_acl_len = 0;
#elif defined(__APPLE__)
  acl_t orig_acl = NULL;
  acl_t new_inherited_acl = NULL;
  int macos_ext_sec = 0;
#endif

  const char *effective_path = cpath;
  struct stat lst;
  if (lstat(cpath, &lst) == 0) {
    if (S_ISLNK(lst.st_mode)) {
      resolved_path = realpath(cpath, NULL);
      if (resolved_path == NULL) {
        int saved = errno;
        if (saved == ENOENT) {
          set_status(out_status, MP_IO_FAILURE, MP_DETAIL_DANGLING_LINK);
        } else {
          map_errno_status(saved, out_status, MP_DETAIL_NONE);
        }
        goto posix_cleanup;
      }
      struct stat st;
      if (stat(resolved_path, &st) != 0) {
        map_errno_status(errno, out_status, MP_DETAIL_NONE);
        goto posix_cleanup;
      }
      if (S_ISDIR(st.st_mode)) {
        set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
        goto posix_cleanup;
      }
      effective_path = resolved_path;
      if (!S_ISREG(st.st_mode)) {
        is_direct_device = 1;
        dev_st = st;
      }
    } else if (S_ISDIR(lst.st_mode)) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
      goto posix_cleanup;
    } else if (!S_ISREG(lst.st_mode)) {
      is_direct_device = 1;
      dev_st = lst;
    }
  } else if (errno != ENOENT) {
    map_errno_status(errno, out_status, MP_DETAIL_NONE);
    goto posix_cleanup;
  }

  if (is_direct_device) {
    if (has_expected_version) {
      set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
      goto posix_cleanup;
    }
#if defined(MOONPRQL_IO_BRIDGE_TEST)
    if (g_test_hooks.before_device_open_hook != NULL) {
      g_test_hooks.before_device_open_hook(g_test_hooks.before_device_open_ctx);
    }
#endif
    /* Open non-blocking first so a FIFO never blocks prior to FD type/identity verification. */
    int fd;
    do {
      fd = open(effective_path, O_WRONLY | O_NONBLOCK | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
      map_errno_status(errno, out_status, MP_DETAIL_WRITE_FAILED);
    } else {
      struct stat opened_st;
      if (fstat(fd, &opened_st) != 0) {
        int saved = errno;
        close(fd);
        map_errno_status(saved, out_status, MP_DETAIL_WRITE_FAILED);
      } else if (S_ISREG(opened_st.st_mode) ||
                 S_ISDIR(opened_st.st_mode) ||
                 opened_st.st_dev != dev_st.st_dev ||
                 opened_st.st_ino != dev_st.st_ino) {
        /* Target changed between classification and open (e.g. FIFO swapped to regular file). */
        close(fd);
        set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
      } else {
        int fl = fcntl(fd, F_GETFL, 0);
        if (fl >= 0 && (fl & O_NONBLOCK) != 0) {
          (void)fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
        }
        if (write_all_posix_fd(fd, data, data_len, out_status)) {
          if (close(fd) != 0) {
            map_errno_status(errno, out_status, MP_DETAIL_WRITE_FAILED);
          }
        } else {
          close(fd);
        }
      }
    }
    goto posix_cleanup;
  }

  if (!split_posix_parent_and_leaf(effective_path, &parent_dir, &leaf_name, out_status)) {
    goto posix_cleanup;
  }

  do {
    dir_fd = open(parent_dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  } while (dir_fd < 0 && errno == EINTR);
  if (dir_fd < 0) {
    map_errno_status(errno, out_status, MP_DETAIL_NONE);
    goto posix_cleanup;
  }

#if defined(__APPLE__)
  errno = 0;
  long ext_sec_val = fpathconf(dir_fd, _PC_EXTENDED_SECURITY_NP);
  if (ext_sec_val > 0) {
    macos_ext_sec = 1;
  } else if (ext_sec_val == 0 ||
             (ext_sec_val < 0 &&
              (errno == 0 || errno == EINVAL || errno == ENOTSUP || errno == EOPNOTSUPP))) {
    macos_ext_sec = 0;
  } else {
    map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
    goto posix_cleanup;
  }
#endif

#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.before_orig_openat_hook != NULL) {
    g_test_hooks.before_orig_openat_hook(g_test_hooks.before_orig_openat_ctx);
  }
#endif

  /* Open with O_NONBLOCK so a concurrently swapped FIFO never blocks prior to fstat. */
  do {
    orig_fd = openat(dir_fd, leaf_name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
  } while (orig_fd < 0 && errno == EINTR);
  if (orig_fd >= 0) {
    if (fstat(orig_fd, &orig_st) != 0) {
      map_errno_status(errno, out_status, MP_DETAIL_NONE);
      goto posix_cleanup;
    }
    if (S_ISDIR(orig_st.st_mode)) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
      goto posix_cleanup;
    }
    if (!S_ISREG(orig_st.st_mode)) {
      set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
      goto posix_cleanup;
    }
    if (has_expected_version) {
      struct stat ver_st;
      if (!verify_posix_fd_version_bounded(orig_fd, &ver_st, expected_version_bytes)) {
        set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
        goto posix_cleanup;
      }
      orig_st = ver_st;
    }
#if defined(__linux__)
#if defined(MOONPRQL_IO_BRIDGE_TEST)
    if (g_test_hooks.fail_get_acl) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
      goto posix_cleanup;
    }
#endif
    ssize_t alen = fgetxattr(orig_fd, "system.posix_acl_access", NULL, 0);
    if (alen > 0) {
      orig_acl_buf = (unsigned char *)malloc((size_t)alen);
      if (orig_acl_buf == NULL) {
        set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
        goto posix_cleanup;
      }
      ssize_t got = fgetxattr(orig_fd, "system.posix_acl_access", orig_acl_buf, (size_t)alen);
      if (got < 0) {
        set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
        goto posix_cleanup;
      }
      orig_acl_len = got;
    } else if (alen < 0 && errno != ENODATA && errno != ENOTSUP && errno != EOPNOTSUPP) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
      goto posix_cleanup;
    }
#elif defined(__APPLE__)
    if (macos_ext_sec) {
      orig_acl = acl_get_fd_np(orig_fd, ACL_TYPE_EXTENDED);
      if (orig_acl == NULL && errno != ENOENT && errno != ENOTSUP && errno != EOPNOTSUPP) {
        set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
        goto posix_cleanup;
      }
    }
#endif
    target_exists = 1;
  } else {
    int open_err = errno;
    if (open_err == ELOOP) {
      set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_SYMLINK_SWAP);
      goto posix_cleanup;
    }
    if (open_err == ENOENT) {
      if (has_expected_version) {
        set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
        goto posix_cleanup;
      }
      target_exists = 0;
#if defined(__linux__)
      ssize_t dlen = fgetxattr(dir_fd, "system.posix_acl_default", NULL, 0);
      if (dlen > 0) {
        dir_def_acl_buf = (unsigned char *)malloc((size_t)dlen);
        if (dir_def_acl_buf == NULL) {
          set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
          goto posix_cleanup;
        }
        ssize_t dgot = fgetxattr(dir_fd, "system.posix_acl_default", dir_def_acl_buf, (size_t)dlen);
        if (dgot < 0 || !linux_derive_access_acl_from_default(dir_def_acl_buf, dgot, (uint16_t)0666)) {
          set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
          goto posix_cleanup;
        }
        dir_def_acl_len = dgot;
      } else if (dlen < 0 && errno != ENODATA && errno != ENOTSUP && errno != EOPNOTSUPP) {
        set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
        goto posix_cleanup;
      }
#elif defined(__APPLE__)
      if (macos_ext_sec) {
        if (!macos_derive_file_inherited_acl(dir_fd, &new_inherited_acl, out_status)) {
          goto posix_cleanup;
        }
      }
#endif
    } else {
      map_errno_status(open_err, out_status, MP_DETAIL_NONE);
      goto posix_cleanup;
    }
  }

#if defined(__APPLE__)
  if (!macos_create_private_tmp_file(dir_fd, macos_ext_sec, tmp_name, sizeof(tmp_name), &tmp_fd, out_status)) {
    goto posix_cleanup;
  }
  have_tmp_file = 1;
#else
  for (int attempt = 0; attempt < 64; ++attempt) {
    uint64_t seq = ++g_tmp_seq;
    int tlen = snprintf(
      tmp_name,
      sizeof(tmp_name),
      ".moonprql.tmp.%ld.%llu",
      (long)getpid(),
      (unsigned long long)seq
    );
    if (tlen <= 0 || (size_t)tlen >= sizeof(tmp_name)) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_OOM);
      goto posix_cleanup;
    }
    tmp_fd = openat(dir_fd, tmp_name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, (mode_t)0600);
    if (tmp_fd >= 0) {
      have_tmp_file = 1;
      break;
    }
    if (errno != EEXIST) {
      map_errno_status(errno, out_status, MP_DETAIL_WRITE_FAILED);
      goto posix_cleanup;
    }
  }
  if (tmp_fd < 0) {
    set_status(out_status, MP_IO_FAILURE, MP_DETAIL_WRITE_FAILED);
    goto posix_cleanup;
  }
#endif

  /* Strip any Linux directory-inherited default ACL IMMEDIATELY BEFORE writing byte 0
   * (on macOS extended-security volumes, openx_np already blocked inheritance atomically
   * at inode creation time via ACL_FLAG_NO_INHERIT). */
  if (!posix_strip_inherited_acl(tmp_fd, out_status)) {
    goto posix_cleanup;
  }
  if (fchmod(tmp_fd, (mode_t)0600) != 0) {
    map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
    goto posix_cleanup;
  }

#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.before_tmp_write_hook != NULL) {
    g_test_hooks.before_tmp_write_hook(tmp_fd, g_test_hooks.before_tmp_write_ctx);
  }
#endif

  if (!write_all_posix_fd(tmp_fd, data, data_len, out_status)) {
    goto posix_cleanup;
  }

  if (target_exists) {
    struct stat tmp_st;
    if (fstat(tmp_fd, &tmp_st) != 0) {
      map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
      goto posix_cleanup;
    }
    if (tmp_st.st_uid != orig_st.st_uid || tmp_st.st_gid != orig_st.st_gid) {
      if (fchown(tmp_fd, orig_st.st_uid, orig_st.st_gid) != 0) {
        map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
        goto posix_cleanup;
      }
    }
#if defined(MOONPRQL_IO_BRIDGE_TEST)
    if (g_test_hooks.fail_set_acl) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_ACL_FAILED);
      goto posix_cleanup;
    }
#endif
#if defined(__linux__)
    if (orig_acl_buf != NULL && orig_acl_len > 0) {
      /* Apply original extended ACL directly from 0600 (atomically setting all
       * ACL entries + 0777 mode/mask bits without any intermediate widening). */
      if (fsetxattr(tmp_fd, "system.posix_acl_access", orig_acl_buf, (size_t)orig_acl_len, 0) != 0) {
        map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
        goto posix_cleanup;
      }
      if ((orig_st.st_mode & 07000) != 0) {
        struct stat post_acl_st;
        if (fstat(tmp_fd, &post_acl_st) != 0 ||
            fchmod(tmp_fd, (post_acl_st.st_mode & 0777) | (orig_st.st_mode & 07000)) != 0) {
          map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
          goto posix_cleanup;
        }
      }
    } else {
      /* Inherited ACL was already stripped before writing byte 0; restore base mode. */
      if (fchmod(tmp_fd, orig_st.st_mode & 07777) != 0) {
        map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
        goto posix_cleanup;
      }
    }
#elif defined(__APPLE__)
    /* Atomically apply original extended ACL (or remove temporary empty ACL)
     * together with original BSD mode bits in one fchmodx_np syscall. */
    if (!macos_apply_final_mode_and_acl(
          tmp_fd,
          macos_ext_sec,
          (mode_t)(orig_st.st_mode & 07777),
          orig_acl,
          out_status
        )) {
      goto posix_cleanup;
    }
#else
    if (fchmod(tmp_fd, orig_st.st_mode & 07777) != 0) {
      map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
      goto posix_cleanup;
    }
#endif
  } else {
#if defined(__linux__)
    if (dir_def_acl_buf != NULL && dir_def_acl_len > 0) {
      /* Parent directory has a default ACL: apply the exact default-derived access ACL
       * (with umask bypassed per POSIX.1e / Linux acl(5)) directly from 0600. */
      if (fsetxattr(tmp_fd, "system.posix_acl_access", dir_def_acl_buf, (size_t)dir_def_acl_len, 0) != 0) {
        map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
        goto posix_cleanup;
      }
    } else {
      mode_t new_mode = (mode_t)(0666 & ~g_saved_umask);
      if (fchmod(tmp_fd, new_mode) != 0) {
        map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
        goto posix_cleanup;
      }
    }
#elif defined(__APPLE__)
    mode_t new_mode = (mode_t)(0666 & ~g_saved_umask);
    if (!macos_apply_final_mode_and_acl(
          tmp_fd,
          macos_ext_sec,
          new_mode,
          new_inherited_acl,
          out_status
        )) {
      goto posix_cleanup;
    }
#else
    mode_t new_mode = (mode_t)(0666 & ~g_saved_umask);
    if (fchmod(tmp_fd, new_mode) != 0) {
      map_errno_status(errno, out_status, MP_DETAIL_ACL_FAILED);
      goto posix_cleanup;
    }
#endif
  }

  if (posix_fsync_strict(tmp_fd) != 0) {
    map_errno_status(errno, out_status, MP_DETAIL_FLUSH_FAILED);
    goto posix_cleanup;
  }
  if (close(tmp_fd) != 0) {
    tmp_fd = -1;
    map_errno_status(errno, out_status, MP_DETAIL_WRITE_FAILED);
    goto posix_cleanup;
  }
  tmp_fd = -1;

#if defined(MOONPRQL_IO_BRIDGE_TEST)
  if (g_test_hooks.before_commit_hook != NULL) {
    g_test_hooks.before_commit_hook(g_test_hooks.before_commit_ctx);
  }
#endif

  if (!target_exists) {
#if defined(MOONPRQL_IO_BRIDGE_TEST)
    if (g_test_hooks.after_check_hook != NULL) {
      g_test_hooks.after_check_hook(g_test_hooks.after_check_ctx);
    }
#endif
    int unlinked_tmp = 0;
    if (posix_commit_new_exclusive(dir_fd, tmp_name, leaf_name, &unlinked_tmp) != 0) {
      int saved = errno;
      if (saved == EEXIST) {
        set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
      } else {
        map_errno_status(saved, out_status, MP_DETAIL_REPLACE_FAILED);
      }
      goto posix_cleanup;
    }
    if (unlinked_tmp) {
      have_tmp_file = 0;
    }
  } else {
    if (has_expected_version) {
      struct stat re_st;
      if (!verify_posix_fd_version_bounded(orig_fd, &re_st, expected_version_bytes)) {
        set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
        goto posix_cleanup;
      }
    }
    struct stat chk_st;
    if (fstatat(dir_fd, leaf_name, &chk_st, AT_SYMLINK_NOFOLLOW) != 0) {
      set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
      goto posix_cleanup;
    }
    if (S_ISLNK(chk_st.st_mode)) {
      set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_SYMLINK_SWAP);
      goto posix_cleanup;
    }
    if (S_ISDIR(chk_st.st_mode)) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_IS_DIRECTORY);
      goto posix_cleanup;
    }
    long long mt1, mtn1, ct1, ctn1, mt2, mtn2, ct2, ctn2;
    stat_times(&orig_st, &mt1, &mtn1, &ct1, &ctn1);
    stat_times(&chk_st, &mt2, &mtn2, &ct2, &ctn2);
    if (chk_st.st_dev != orig_st.st_dev ||
        chk_st.st_ino != orig_st.st_ino ||
        chk_st.st_size != orig_st.st_size ||
        mt1 != mt2 || mtn1 != mtn2 || ct1 != ct2 || ctn1 != ctn2) {
      set_status(out_status, MP_IO_CONFLICT, MP_DETAIL_CONCURRENT_MOD);
      goto posix_cleanup;
    }
    if (posix_renameat_checked(dir_fd, tmp_name, leaf_name) != 0) {
      map_errno_status(errno, out_status, MP_DETAIL_REPLACE_FAILED);
      goto posix_cleanup;
    }
    have_tmp_file = 0;
  }

posix_cleanup:
  if (tmp_fd >= 0) {
    close(tmp_fd);
  }
  if (have_tmp_file && dir_fd >= 0) {
    (void)unlinkat(dir_fd, tmp_name, 0);
  }
  if (orig_fd >= 0) {
    close(orig_fd);
  }
  if (dir_fd >= 0) {
    close(dir_fd);
  }
#if defined(__linux__)
  free(orig_acl_buf);
  free(dir_def_acl_buf);
#elif defined(__APPLE__)
  if (orig_acl != NULL) {
    acl_free(orig_acl);
  }
  if (new_inherited_acl != NULL) {
    acl_free(new_inherited_acl);
  }
#endif
  free(leaf_name);
  free(parent_dir);
  free(resolved_path);
  free(cpath);
  return out_status[0];
#endif
}

/* ==================== Standard Stream Writer ==================== */

MOONBIT_FFI_EXPORT
int32_t moonprql_write_stream(
  int32_t stream_id,
  moonbit_bytes_t content_bytes,
  int32_t *out_status
) {
  set_status(out_status, MP_IO_OK, MP_DETAIL_NONE);
  FILE *fp = (stream_id == 1) ? stdout : stderr;
  const unsigned char *data = (const unsigned char *)content_bytes;
  size_t len = (size_t)Moonbit_array_length(content_bytes);

  clearerr(fp);
  size_t off = 0;
  while (off < len) {
    errno = 0;
    size_t n = fwrite(data + off, 1, len - off, fp);
    if (n > 0) {
      off += n;
    }
    if (off < len) {
      if (ferror(fp)) {
        int saved = errno;
#if !defined(_WIN32)
        if (saved == EINTR) {
          clearerr(fp);
          continue;
        }
#endif
        clearerr(fp);
#if defined(_WIN32)
        DWORD werr = GetLastError();
        if (saved == EPIPE || werr == ERROR_BROKEN_PIPE || werr == ERROR_NO_DATA) {
          set_status(out_status, MP_IO_FAILURE, MP_DETAIL_BROKEN_PIPE);
        } else if (saved != 0) {
          map_errno_status(saved, out_status, MP_DETAIL_WRITE_FAILED);
        } else {
          map_winerr_status(werr, out_status, MP_DETAIL_WRITE_FAILED);
        }
#else
        map_errno_status(saved, out_status, MP_DETAIL_WRITE_FAILED);
#endif
        return out_status[0];
      }
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_WRITE_FAILED);
      return out_status[0];
    }
  }

  errno = 0;
  if (fflush(fp) != 0 || ferror(fp)) {
    int saved = errno;
    clearerr(fp);
#if defined(_WIN32)
    DWORD werr = GetLastError();
    if (saved == EPIPE || werr == ERROR_BROKEN_PIPE || werr == ERROR_NO_DATA) {
      set_status(out_status, MP_IO_FAILURE, MP_DETAIL_BROKEN_PIPE);
    } else if (saved != 0) {
      map_errno_status(saved, out_status, MP_DETAIL_WRITE_FAILED);
    } else {
      map_winerr_status(werr, out_status, MP_DETAIL_WRITE_FAILED);
    }
#else
    map_errno_status(saved, out_status, MP_DETAIL_WRITE_FAILED);
#endif
    return out_status[0];
  }

  return MP_IO_OK;
}
