/*
 * Native fault-injection test harness for `cmd/moonprql/io_bridge.c`.
 * Compiles `io_bridge.c` directly with `MOONPRQL_IO_BRIDGE_TEST` enabled and exercises
 * `MpIoTestHooks` inside the real MoonBit native runtime across Windows, Linux, and macOS.
 */

#define MOONPRQL_IO_BRIDGE_TEST 1
#include "../../cmd/moonprql/io_bridge.c"

#if !defined(_WIN32)
#include <dirent.h>
#endif

static const char *MP_TMP_PREFIX = ".moonprql.tmp.";

static moonbit_bytes_t mp_make_bytes_from_cstr(const char *s) {
  size_t n = strlen(s);
  moonbit_bytes_t b = moonbit_make_bytes_raw((int32_t)n);
  if (n > 0) {
    memcpy(b, s, n);
  }
  return b;
}

static int mp_write_raw_file(const char *path, const char *data) {
  FILE *fp = fopen(path, "wb");
  if (fp == NULL) {
    return 0;
  }
  size_t n = strlen(data);
  int ok = (n == 0 || fwrite(data, 1, n, fp) == n);
  if (fclose(fp) != 0) {
    ok = 0;
  }
  return ok;
}

static int mp_write_repeated_file(const char *path, uint8_t byte_val, size_t total_len) {
  FILE *fp = fopen(path, "wb");
  if (fp == NULL) {
    return 0;
  }
  uint8_t buf[16384];
  memset(buf, byte_val, sizeof(buf));
  size_t rem = total_len;
  int ok = 1;
  while (rem > 0) {
    size_t chunk = (rem < sizeof(buf)) ? rem : sizeof(buf);
    if (fwrite(buf, 1, chunk, fp) != chunk) {
      ok = 0;
      break;
    }
    rem -= chunk;
  }
  if (fclose(fp) != 0) {
    ok = 0;
  }
  return ok;
}

static int mp_read_raw_file(const char *path, char *buf, size_t cap, size_t *out_len) {
  FILE *fp = fopen(path, "rb");
  if (fp == NULL) {
    return 0;
  }
  size_t n = fread(buf, 1, cap - 1, fp);
  int err = ferror(fp);
  fclose(fp);
  if (err) {
    return 0;
  }
  buf[n] = '\0';
  if (out_len != NULL) {
    *out_len = n;
  }
  return 1;
}

static int mp_count_temp_leaks(const char *dir) {
  size_t plen = strlen(MP_TMP_PREFIX);
  int count = 0;
#if defined(_WIN32)
  char pattern[1024];
  snprintf(pattern, sizeof(pattern), "%s\\*", dir);
  WIN32_FIND_DATAA fd;
  HANDLE h = FindFirstFileA(pattern, &fd);
  if (h == INVALID_HANDLE_VALUE) {
    return -1;
  }
  do {
    if (strncmp(fd.cFileName, MP_TMP_PREFIX, plen) == 0) {
      count++;
    }
  } while (FindNextFileA(h, &fd));
  FindClose(h);
#else
  DIR *d = opendir(dir);
  if (d == NULL) {
    return -1;
  }
  struct dirent *ent;
  while ((ent = readdir(d)) != NULL) {
    if (strncmp(ent->d_name, MP_TMP_PREFIX, plen) == 0) {
      count++;
    }
  }
  closedir(d);
#endif
  return count;
}

static int mp_check_no_temp_leaks(const char *dir) {
  return mp_count_temp_leaks(dir) == 0;
}

typedef struct {
  const char *path;
  const char *payload;
  int called;
} HookWriteCtx;

static void hook_append_bytes(void *vctx) {
  HookWriteCtx *ctx = (HookWriteCtx *)vctx;
  ctx->called++;
  FILE *fp = fopen(ctx->path, "ab");
  if (fp != NULL) {
    fwrite(ctx->payload, 1, strlen(ctx->payload), fp);
    fclose(fp);
  }
}

static void hook_overwrite_file(void *vctx) {
  HookWriteCtx *ctx = (HookWriteCtx *)vctx;
  ctx->called++;
  mp_write_raw_file(ctx->path, ctx->payload);
}

#if defined(_WIN32)
static void hook_delete_file(void *vctx) {
  HookWriteCtx *ctx = (HookWriteCtx *)vctx;
  ctx->called++;
  DeleteFileA(ctx->path);
}
#endif

#if !defined(_WIN32)
typedef struct {
  int observed_mode;
  int called;
} TmpModeCtx;

static void hook_check_tmp_mode(int fd, void *vctx) {
  TmpModeCtx *ctx = (TmpModeCtx *)vctx;
  ctx->called++;
  struct stat st;
  if (fstat(fd, &st) == 0) {
    ctx->observed_mode = (int)(st.st_mode & 0777);
  } else {
    ctx->observed_mode = -1;
  }
}

typedef struct {
  const char *path;
  const char *target;
  int called;
} SymlinkSwapCtx;

static void hook_swap_to_symlink(void *vctx) {
  SymlinkSwapCtx *ctx = (SymlinkSwapCtx *)vctx;
  ctx->called++;
  unlink(ctx->path);
  (void)symlink(ctx->target, ctx->path);
}
#endif

#define RUN_CASE(name, expr)                                          \
  do {                                                                \
    total++;                                                          \
    moonprql_test_reset_hooks();                                      \
    if (expr) {                                                       \
      passed++;                                                       \
      fprintf(stdout, "[PASS] %s\n", (name));                         \
    } else {                                                          \
      fprintf(stderr, "[FAIL] %s\n", (name));                         \
    }                                                                 \
  } while (0)

static int case_temp_leak_detector_self_check(const char *dir) {
  char sentinel[1024];
  snprintf(sentinel, sizeof(sentinel), "%s/.moonprql.tmp.99999.1", dir);
  if (!mp_check_no_temp_leaks(dir)) return 0;
  if (!mp_write_raw_file(sentinel, "leak\n")) return 0;
  int detected = (mp_count_temp_leaks(dir) == 1 && !mp_check_no_temp_leaks(dir));
#if defined(_WIN32)
  DeleteFileA(sentinel);
#else
  unlink(sentinel);
#endif
  return detected && mp_check_no_temp_leaks(dir);
}

static int case_roundtrip_and_verify_bytes(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t01_roundtrip.prql", dir);
  int32_t st[2] = {0, 0};
  const char *v1 = "from t | select { a }\n";
  const char *v2 = "from t\nselect { a }\n";
  moonbit_bytes_t pb = mp_make_bytes_from_cstr(p);
  int32_t rc = moonprql_write_file(pb, mp_make_bytes_from_cstr(v1), mp_make_bytes_from_cstr(""), st);
  if (rc != MP_IO_OK || st[0] != MP_IO_OK) return 0;

  moonbit_bytes_t *pair = moonprql_read_file(pb, 65536, st);
  if (st[0] != MP_IO_OK) return 0;
  moonbit_bytes_t content = pair[0];
  moonbit_bytes_t token = pair[1];
  if ((size_t)Moonbit_array_length(content) != strlen(v1) || Moonbit_array_length(token) <= 0) return 0;

  rc = moonprql_write_file(pb, mp_make_bytes_from_cstr(v2), token, st);
  if (rc != MP_IO_OK || st[0] != MP_IO_OK) return 0;
  if (moonprql_test_hooks()->last_verify_bytes_read != (uint64_t)strlen(v1)) return 0;

  char disk[256];
  if (!mp_read_raw_file(p, disk, sizeof(disk), NULL)) return 0;
  return strcmp(disk, v2) == 0 && mp_check_no_temp_leaks(dir);
}

static int case_fail_read_version_meta(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t02_meta.prql", dir);
  if (!mp_write_raw_file(p, "from t\n")) return 0;
  moonprql_test_hooks()->fail_read_version_meta = 1;
  int32_t st[2] = {0, 0};
  (void)moonprql_read_file(mp_make_bytes_from_cstr(p), 65536, st);
  return st[0] == MP_IO_FAILURE && st[1] == MP_DETAIL_METADATA_FAILED;
}

static int case_after_read_eof_concurrent_append(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t03_eof.prql", dir);
  if (!mp_write_raw_file(p, "from t\n")) return 0;
  HookWriteCtx ctx = {p, "#extra", 0};
  moonprql_test_hooks()->after_read_eof_hook = hook_append_bytes;
  moonprql_test_hooks()->after_read_eof_ctx = &ctx;
  int32_t st[2] = {0, 0};
  (void)moonprql_read_file(mp_make_bytes_from_cstr(p), 65536, st);
  return ctx.called == 1 && st[0] == MP_IO_FAILURE && st[1] == MP_DETAIL_METADATA_FAILED;
}

static int case_stale_version_reads_zero_bytes(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t04_stale.prql", dir);
  if (!mp_write_raw_file(p, "from a\n")) return 0;
  int32_t st[2] = {0, 0};
  moonbit_bytes_t pb = mp_make_bytes_from_cstr(p);
  moonbit_bytes_t *pair = moonprql_read_file(pb, 65536, st);
  if (st[0] != MP_IO_OK) return 0;
  moonbit_bytes_t stale_token = pair[1];

  if (!mp_write_raw_file(p, "from newer_concurrent_content\n")) return 0;

  moonprql_test_hooks()->last_verify_bytes_read = 9999;
  int32_t rc = moonprql_write_file(pb, mp_make_bytes_from_cstr("from stale_write\n"), stale_token, st);
  char disk[256];
  if (!mp_read_raw_file(p, disk, sizeof(disk), NULL)) return 0;
  return rc == MP_IO_CONFLICT &&
         st[0] == MP_IO_CONFLICT &&
         st[1] == MP_DETAIL_CONCURRENT_MOD &&
         moonprql_test_hooks()->last_verify_bytes_read == 0 &&
         strcmp(disk, "from newer_concurrent_content\n") == 0;
}

/* Construct a REAL (MP_MAX_VERIFY_BYTES + 1)-byte file AND a version token whose OS metadata
 * and SHA-256 genuinely match that file, proving the independent MP_MAX_VERIFY_BYTES cap rejects
 * it before reading a single byte (last_verify_bytes_read == 0). */
static int case_over_1mib_verify_cap_real_fixture(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t05_cap_real.prql", dir);
  size_t over_size = (size_t)MP_MAX_VERIFY_BYTES + 1u;
  if (!mp_write_repeated_file(p, (uint8_t)'a', over_size)) return 0;

  /* Compute exact SHA-256 of the real file so metadata + digest both match. */
  MpSha256Ctx sha;
  mp_sha256_init(&sha);
  uint8_t chunk[16384];
  memset(chunk, 'a', sizeof(chunk));
  size_t rem = over_size;
  while (rem > 0) {
    size_t n = (rem < sizeof(chunk)) ? rem : sizeof(chunk);
    mp_sha256_update(&sha, chunk, n);
    rem -= n;
  }
  char hex[65];
  mp_sha256_final_hex(&sha, hex);

  char real_over_token[256];
#if defined(_WIN32)
  HANDLE h = CreateFileA(
    p,
    FILE_READ_ATTRIBUTES,
    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
    NULL,
    OPEN_EXISTING,
    FILE_ATTRIBUTE_NORMAL,
    NULL
  );
  if (h == INVALID_HANDLE_VALUE) return 0;
  BY_HANDLE_FILE_INFORMATION fi;
  if (!GetFileInformationByHandle(h, &fi)) {
    CloseHandle(h);
    return 0;
  }
  long long ctime_val = 0;
  FILE_BASIC_INFO bi;
  if (GetFileInformationByHandleEx(h, FileBasicInfo, &bi, (DWORD)sizeof(bi))) {
    ctime_val = (long long)bi.ChangeTime.QuadPart;
  }
  CloseHandle(h);
  snprintf(
    real_over_token,
    sizeof(real_over_token),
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
#else
  struct stat st_over;
  if (stat(p, &st_over) != 0) return 0;
  long long mt_s, mt_ns, ct_s, ct_ns;
  stat_times(&st_over, &mt_s, &mt_ns, &ct_s, &ct_ns);
  snprintf(
    real_over_token,
    sizeof(real_over_token),
    "v1:posix:%llx:%llx:%llx:%llx:%llx:%llx:%llx:%s",
    (unsigned long long)st_over.st_dev,
    (unsigned long long)st_over.st_ino,
    (unsigned long long)st_over.st_size,
    (unsigned long long)mt_s,
    (unsigned long long)mt_ns,
    (unsigned long long)ct_s,
    (unsigned long long)ct_ns,
    hex
  );
#endif

  moonprql_test_hooks()->last_verify_bytes_read = 7777;
  int32_t st[2] = {0, 0};
  int32_t rc = moonprql_write_file(
    mp_make_bytes_from_cstr(p),
    mp_make_bytes_from_cstr("from overwrite\n"),
    mp_make_bytes_from_cstr(real_over_token),
    st
  );
  int ok = (rc == MP_IO_CONFLICT &&
            st[0] == MP_IO_CONFLICT &&
            st[1] == MP_DETAIL_CONCURRENT_MOD &&
            moonprql_test_hooks()->last_verify_bytes_read == 0 &&
            mp_check_no_temp_leaks(dir));
#if defined(_WIN32)
  DeleteFileA(p);
#else
  unlink(p);
#endif
  return ok;
}

static int case_new_file_concurrent_create_conflict(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t06_new_race.prql", dir);
  HookWriteCtx ctx = {p, "created-by-racer\n", 0};
  moonprql_test_hooks()->before_commit_hook = hook_overwrite_file;
  moonprql_test_hooks()->before_commit_ctx = &ctx;
  int32_t st[2] = {0, 0};
  int32_t rc = moonprql_write_file(
    mp_make_bytes_from_cstr(p),
    mp_make_bytes_from_cstr("from loser\n"),
    mp_make_bytes_from_cstr(""),
    st
  );
  char disk[256];
  if (!mp_read_raw_file(p, disk, sizeof(disk), NULL)) return 0;
  return ctx.called == 1 &&
         rc == MP_IO_CONFLICT &&
         st[0] == MP_IO_CONFLICT &&
         st[1] == MP_DETAIL_CONCURRENT_MOD &&
         strcmp(disk, "created-by-racer\n") == 0 &&
         mp_check_no_temp_leaks(dir);
}

static int case_fail_flush_preserves_original(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t07_flush.prql", dir);
  if (!mp_write_raw_file(p, "original\n")) return 0;
#if defined(_WIN32)
  moonprql_test_hooks()->fail_flush_errno_or_winerr = (int)ERROR_IO_DEVICE;
#else
  moonprql_test_hooks()->fail_flush_errno_or_winerr = EIO;
#endif
  int32_t st[2] = {0, 0};
  int32_t rc = moonprql_write_file(
    mp_make_bytes_from_cstr(p),
    mp_make_bytes_from_cstr("replacement\n"),
    mp_make_bytes_from_cstr(""),
    st
  );
  char disk[256];
  if (!mp_read_raw_file(p, disk, sizeof(disk), NULL)) return 0;
  return rc == MP_IO_FAILURE &&
         st[0] == MP_IO_FAILURE &&
         st[1] == MP_DETAIL_FLUSH_FAILED &&
         strcmp(disk, "original\n") == 0 &&
         mp_check_no_temp_leaks(dir);
}

static int case_fail_replace_preserves_original(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t08_replace.prql", dir);
  if (!mp_write_raw_file(p, "keep-me\n")) return 0;
#if defined(_WIN32)
  moonprql_test_hooks()->fail_replace_errno_or_winerr = (int)ERROR_SHARING_VIOLATION;
#else
  moonprql_test_hooks()->fail_replace_errno_or_winerr = EIO;
#endif
  int32_t st[2] = {0, 0};
  int32_t rc = moonprql_write_file(
    mp_make_bytes_from_cstr(p),
    mp_make_bytes_from_cstr("should-not-land\n"),
    mp_make_bytes_from_cstr(""),
    st
  );
  char disk[256];
  if (!mp_read_raw_file(p, disk, sizeof(disk), NULL)) return 0;
  return rc != MP_IO_OK &&
         st[0] != MP_IO_OK &&
         strcmp(disk, "keep-me\n") == 0 &&
         mp_check_no_temp_leaks(dir);
}

static int case_fail_get_acl(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t09_get_acl.prql", dir);
  if (!mp_write_raw_file(p, "orig-acl\n")) return 0;
  moonprql_test_hooks()->fail_get_acl = 1;
  int32_t st[2] = {0, 0};
  int32_t rc = moonprql_write_file(
    mp_make_bytes_from_cstr(p),
    mp_make_bytes_from_cstr("new-acl\n"),
    mp_make_bytes_from_cstr(""),
    st
  );
  char disk[256];
  if (!mp_read_raw_file(p, disk, sizeof(disk), NULL)) return 0;
  return rc == MP_IO_FAILURE &&
         st[0] == MP_IO_FAILURE &&
         st[1] == MP_DETAIL_ACL_FAILED &&
         strcmp(disk, "orig-acl\n") == 0 &&
         mp_check_no_temp_leaks(dir);
}

static int case_fail_set_acl(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t10_set_acl.prql", dir);
  if (!mp_write_raw_file(p, "orig-set-acl\n")) return 0;
  moonprql_test_hooks()->fail_set_acl = 1;
  int32_t st[2] = {0, 0};
  int32_t rc = moonprql_write_file(
    mp_make_bytes_from_cstr(p),
    mp_make_bytes_from_cstr("new-set-acl\n"),
    mp_make_bytes_from_cstr(""),
    st
  );
  char disk[256];
  if (!mp_read_raw_file(p, disk, sizeof(disk), NULL)) return 0;
  return rc == MP_IO_FAILURE &&
         st[0] == MP_IO_FAILURE &&
         st[1] == MP_DETAIL_ACL_FAILED &&
         strcmp(disk, "orig-set-acl\n") == 0 &&
         mp_check_no_temp_leaks(dir);
}

#if defined(_WIN32)
static int case_win_fail_vol_info(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t11_vol.prql", dir);
  moonprql_test_hooks()->fail_vol_info_winerr = (int)ERROR_ACCESS_DENIED;
  int32_t st[2] = {0, 0};
  int32_t rc = moonprql_write_file(
    mp_make_bytes_from_cstr(p),
    mp_make_bytes_from_cstr("v\n"),
    mp_make_bytes_from_cstr(""),
    st
  );
  return rc == MP_IO_PERMISSION_DENIED &&
         st[0] == MP_IO_PERMISSION_DENIED &&
         st[1] == MP_DETAIL_ACL_FAILED &&
         mp_check_no_temp_leaks(dir);
}

static int case_win_rename_fallback_succeeds(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t12_win_fb.prql", dir);
  if (!mp_write_raw_file(p, "before-fb\n")) return 0;
  int32_t st[2] = {0, 0};
  moonbit_bytes_t pb = mp_make_bytes_from_cstr(p);
  moonbit_bytes_t *pair = moonprql_read_file(pb, 65536, st);
  if (st[0] != MP_IO_OK) return 0;

  moonprql_test_hooks()->force_win_rename_fallback = 1;
  int32_t rc = moonprql_write_file(pb, mp_make_bytes_from_cstr("after-fb\n"), pair[1], st);
  char disk[256];
  if (!mp_read_raw_file(p, disk, sizeof(disk), NULL)) return 0;
  return rc == MP_IO_OK &&
         moonprql_test_hooks()->used_win_fallback == 1 &&
         strcmp(disk, "after-fb\n") == 0 &&
         mp_check_no_temp_leaks(dir);
}

static int case_win_fallback_concurrent_mod(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t13_win_fb_mod.prql", dir);
  if (!mp_write_raw_file(p, "initial\n")) return 0;
  int32_t st[2] = {0, 0};
  moonbit_bytes_t pb = mp_make_bytes_from_cstr(p);
  moonbit_bytes_t *pair = moonprql_read_file(pb, 65536, st);
  if (st[0] != MP_IO_OK) return 0;

  HookWriteCtx ctx = {p, "raced-after-primary-fail\n", 0};
  moonprql_test_hooks()->force_win_rename_fallback = 1;
  moonprql_test_hooks()->after_win_primary_fail_hook = hook_overwrite_file;
  moonprql_test_hooks()->after_win_primary_fail_ctx = &ctx;
  int32_t rc = moonprql_write_file(pb, mp_make_bytes_from_cstr("stale-fallback\n"), pair[1], st);
  char disk[256];
  if (!mp_read_raw_file(p, disk, sizeof(disk), NULL)) return 0;
  return ctx.called == 1 &&
         rc == MP_IO_CONFLICT &&
         st[0] == MP_IO_CONFLICT &&
         st[1] == MP_DETAIL_CONCURRENT_MOD &&
         strcmp(disk, "raced-after-primary-fail\n") == 0 &&
         mp_check_no_temp_leaks(dir);
}

static int case_win_fallback_concurrent_delete(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t14_win_fb_del.prql", dir);
  if (!mp_write_raw_file(p, "initial\n")) return 0;
  int32_t st[2] = {0, 0};
  moonbit_bytes_t pb = mp_make_bytes_from_cstr(p);
  moonbit_bytes_t *pair = moonprql_read_file(pb, 65536, st);
  if (st[0] != MP_IO_OK) return 0;

  HookWriteCtx ctx = {p, "", 0};
  moonprql_test_hooks()->force_win_rename_fallback = 1;
  moonprql_test_hooks()->after_win_primary_fail_hook = hook_delete_file;
  moonprql_test_hooks()->after_win_primary_fail_ctx = &ctx;
  int32_t rc = moonprql_write_file(pb, mp_make_bytes_from_cstr("stale-del\n"), pair[1], st);
  return ctx.called == 1 &&
         rc == MP_IO_CONFLICT &&
         st[0] == MP_IO_CONFLICT &&
         st[1] == MP_DETAIL_CONCURRENT_MOD &&
         mp_check_no_temp_leaks(dir);
}
#else
static int case_posix_tmp_mode_0600(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t11_posix_mode.prql", dir);
  TmpModeCtx ctx = {-1, 0};
  moonprql_test_hooks()->before_tmp_write_hook = hook_check_tmp_mode;
  moonprql_test_hooks()->before_tmp_write_ctx = &ctx;
  int32_t st[2] = {0, 0};
  int32_t rc = moonprql_write_file(
    mp_make_bytes_from_cstr(p),
    mp_make_bytes_from_cstr("from t\n"),
    mp_make_bytes_from_cstr(""),
    st
  );
  return rc == MP_IO_OK && ctx.called == 1 && ctx.observed_mode == 0600 && mp_check_no_temp_leaks(dir);
}

static int case_posix_linkat_fallback_and_conflict(const char *dir) {
  char p1[1024];
  snprintf(p1, sizeof(p1), "%s/t12a_linkat.prql", dir);
  moonprql_test_hooks()->force_posix_linkat_fallback = 1;
  int32_t st[2] = {0, 0};
  int32_t rc1 = moonprql_write_file(
    mp_make_bytes_from_cstr(p1),
    mp_make_bytes_from_cstr("via-linkat\n"),
    mp_make_bytes_from_cstr(""),
    st
  );
  if (rc1 != MP_IO_OK) return 0;

  char p2[1024];
  snprintf(p2, sizeof(p2), "%s/t12b_linkat_race.prql", dir);
  moonprql_test_reset_hooks();
  HookWriteCtx ctx = {p2, "raced-linkat\n", 0};
  moonprql_test_hooks()->force_posix_linkat_fallback = 1;
  moonprql_test_hooks()->before_commit_hook = hook_overwrite_file;
  moonprql_test_hooks()->before_commit_ctx = &ctx;
  int32_t rc2 = moonprql_write_file(
    mp_make_bytes_from_cstr(p2),
    mp_make_bytes_from_cstr("loser\n"),
    mp_make_bytes_from_cstr(""),
    st
  );
  char disk[256];
  if (!mp_read_raw_file(p2, disk, sizeof(disk), NULL)) return 0;
  return ctx.called == 1 &&
         rc2 == MP_IO_CONFLICT &&
         st[0] == MP_IO_CONFLICT &&
         strcmp(disk, "raced-linkat\n") == 0 &&
         mp_check_no_temp_leaks(dir);
}

static int case_posix_orig_symlink_swap(const char *dir) {
  char p[1024];
  char target[1024];
  snprintf(p, sizeof(p), "%s/t13_sym.prql", dir);
  snprintf(target, sizeof(target), "%s/t13_other.prql", dir);
  if (!mp_write_raw_file(p, "orig\n") || !mp_write_raw_file(target, "other\n")) return 0;
  SymlinkSwapCtx ctx = {p, target, 0};
  moonprql_test_hooks()->before_orig_openat_hook = hook_swap_to_symlink;
  moonprql_test_hooks()->before_orig_openat_ctx = &ctx;
  int32_t st[2] = {0, 0};
  int32_t rc = moonprql_write_file(
    mp_make_bytes_from_cstr(p),
    mp_make_bytes_from_cstr("new\n"),
    mp_make_bytes_from_cstr(""),
    st
  );
  return ctx.called == 1 &&
         rc == MP_IO_CONFLICT &&
         st[1] == MP_DETAIL_SYMLINK_SWAP &&
         mp_check_no_temp_leaks(dir);
}

static int case_posix_mode_preservation(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t14_perm.prql", dir);
  if (!mp_write_raw_file(p, "v1\n")) return 0;
  if (chmod(p, 0640) != 0) return 0;
  int32_t st[2] = {0, 0};
  moonbit_bytes_t pb = mp_make_bytes_from_cstr(p);
  moonbit_bytes_t *pair = moonprql_read_file(pb, 65536, st);
  if (st[0] != MP_IO_OK) return 0;

  int32_t rc = moonprql_write_file(pb, mp_make_bytes_from_cstr("v2\n"), pair[1], st);
  struct stat st_after;
  if (rc != MP_IO_OK || stat(p, &st_after) != 0) return 0;
  char disk[256];
  if (!mp_read_raw_file(p, disk, sizeof(disk), NULL)) return 0;
  return (st_after.st_mode & 0777) == 0640 &&
         strcmp(disk, "v2\n") == 0 &&
         mp_check_no_temp_leaks(dir);
}

static int case_posix_after_check_hook_new_file_race(const char *dir) {
  char p[1024];
  snprintf(p, sizeof(p), "%s/t15_after_check.prql", dir);
  HookWriteCtx ctx = {p, "raced-in-after-check\n", 0};
  moonprql_test_hooks()->after_check_hook = hook_overwrite_file;
  moonprql_test_hooks()->after_check_ctx = &ctx;
  int32_t st[2] = {0, 0};
  int32_t rc = moonprql_write_file(
    mp_make_bytes_from_cstr(p),
    mp_make_bytes_from_cstr("loser-new\n"),
    mp_make_bytes_from_cstr(""),
    st
  );
  char disk[256];
  if (!mp_read_raw_file(p, disk, sizeof(disk), NULL)) return 0;
  return ctx.called == 1 &&
         rc == MP_IO_CONFLICT &&
         st[0] == MP_IO_CONFLICT &&
         st[1] == MP_DETAIL_CONCURRENT_MOD &&
         strcmp(disk, "raced-in-after-check\n") == 0 &&
         mp_check_no_temp_leaks(dir);
}
#endif

MOONBIT_FFI_EXPORT
int32_t moonprql_run_io_bridge_tests(
  moonbit_bytes_t temp_dir_bytes,
  int32_t *out_counts
) {
  int32_t dir_len = Moonbit_array_length(temp_dir_bytes);
  if (dir_len <= 0 || dir_len >= 900) {
    out_counts[0] = 0;
    out_counts[1] = 0;
    return 1;
  }
  char dir[960];
  memcpy(dir, temp_dir_bytes, (size_t)dir_len);
  dir[dir_len] = '\0';

  int32_t passed = 0;
  int32_t total = 0;

  RUN_CASE("t00_temp_leak_detector_self_check", case_temp_leak_detector_self_check(dir));
  RUN_CASE("t01_roundtrip_and_verify_bytes", case_roundtrip_and_verify_bytes(dir));
  RUN_CASE("t02_fail_read_version_meta", case_fail_read_version_meta(dir));
  RUN_CASE("t03_after_read_eof_concurrent_append", case_after_read_eof_concurrent_append(dir));
  RUN_CASE("t04_stale_version_reads_zero_bytes", case_stale_version_reads_zero_bytes(dir));
  RUN_CASE("t05_over_1mib_verify_cap_real_fixture", case_over_1mib_verify_cap_real_fixture(dir));
  RUN_CASE("t06_new_file_concurrent_create_conflict", case_new_file_concurrent_create_conflict(dir));
  RUN_CASE("t07_fail_flush_preserves_original", case_fail_flush_preserves_original(dir));
  RUN_CASE("t08_fail_replace_preserves_original", case_fail_replace_preserves_original(dir));
  RUN_CASE("t09_fail_get_acl", case_fail_get_acl(dir));
  RUN_CASE("t10_fail_set_acl", case_fail_set_acl(dir));
#if defined(_WIN32)
  RUN_CASE("t11_win_fail_vol_info", case_win_fail_vol_info(dir));
  RUN_CASE("t12_win_rename_fallback_succeeds", case_win_rename_fallback_succeeds(dir));
  RUN_CASE("t13_win_fallback_concurrent_mod", case_win_fallback_concurrent_mod(dir));
  RUN_CASE("t14_win_fallback_concurrent_delete", case_win_fallback_concurrent_delete(dir));
#else
  RUN_CASE("t11_posix_tmp_mode_0600", case_posix_tmp_mode_0600(dir));
  RUN_CASE("t12_posix_linkat_fallback_and_conflict", case_posix_linkat_fallback_and_conflict(dir));
  RUN_CASE("t13_posix_orig_symlink_swap", case_posix_orig_symlink_swap(dir));
  RUN_CASE("t14_posix_mode_preservation", case_posix_mode_preservation(dir));
  RUN_CASE("t15_posix_after_check_hook_new_file_race", case_posix_after_check_hook_new_file_race(dir));
#endif

  moonprql_test_reset_hooks();
  out_counts[0] = passed;
  out_counts[1] = total;
  return (passed == total) ? 0 : 1;
}
