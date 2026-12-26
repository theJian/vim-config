//! This library provides Rust Git discovery and structured queries to Neovim
//! through LuaJIT FFI. Lua callers use `require('ffi.git')` to run lookups in
//! libuv workers and receive results on Neovim's main loop.
//!
//! Every exported lookup returns an `int32_t` status code (`0` on success,
//! `-1` on lookup/argument failure, `-2` when a caller-owned branch buffer is
//! too small, `-3` on a caught Rust panic). `ffi_git_branch` and
//! `ffi_git_status` write into caller-owned buffers. Structured queries
//! (`ffi_git_discover`, `ffi_git_head`, `ffi_git_changes`, `ffi_git_stashes`,
//! `ffi_git_revwalk`, and `ffi_git_diff_file`) write a Rust-allocated
//! MessagePack byte slice descriptor into a caller-provided `FfiBuf *out`,
//! decoded with `vim.mpack.decode` and released with `ffi_git_free`.
//!
//! Build with `cargo build --release` before importing the Lua wrapper, and
//! restart Neovim after building or replacing the library.

mod git;

pub use git::GitCounts;

use std::ffi::{CStr, c_char};
use std::panic::catch_unwind;
use std::path::Path;

const OK: i32 = 0;
const LOOKUP_FAILED: i32 = -1;
const BUFFER_TOO_SMALL: i32 = -2;
const PANICKED: i32 = -3;

/// Descriptor for a Rust-allocated byte slice written into caller-owned storage.
/// Release with `ffi_git_free`, which frees the slice and zeroes `*buf`.
#[repr(C)]
#[derive(Copy, Clone)]
pub struct FfiBuf {
    pub ptr: *const u8,
    pub len: usize,
}

impl FfiBuf {
    const EMPTY: Self = Self {
        ptr: std::ptr::null(),
        len: 0,
    };

    fn from_vec(bytes: Vec<u8>) -> Self {
        if bytes.is_empty() {
            return Self::EMPTY;
        }
        let len = bytes.len();
        let ptr = Box::into_raw(bytes.into_boxed_slice())
            .cast::<u8>()
            .cast_const();
        Self { ptr, len }
    }

    unsafe fn free(buf: *mut Self) {
        if buf.is_null() {
            return;
        }
        let slot = unsafe { &mut *buf };
        let ptr = slot.ptr;
        let len = slot.len;
        slot.ptr = std::ptr::null();
        slot.len = 0;
        if !ptr.is_null() {
            unsafe {
                drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(
                    ptr.cast_mut(),
                    len,
                )));
            }
        }
    }
}

fn filesystem_path(path: &CStr) -> Result<&Path, git2::Error> {
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        Ok(Path::new(std::ffi::OsStr::from_bytes(path.to_bytes())))
    }
    #[cfg(not(unix))]
    {
        path.to_str()
            .map(Path::new)
            .map_err(|err| git2::Error::from_str(&err.to_string()))
    }
}

unsafe fn finish_buf(result: std::thread::Result<Option<Vec<u8>>>, out: *mut FfiBuf) -> i32 {
    match result {
        Ok(Some(bytes)) => {
            unsafe { out.write(FfiBuf::from_vec(bytes)) };
            OK
        }
        Ok(None) => {
            unsafe { out.write(FfiBuf::EMPTY) };
            LOOKUP_FAILED
        }
        Err(_) => {
            unsafe { out.write(FfiBuf::EMPTY) };
            PANICKED
        }
    }
}

/// Releases the byte slice owned by `*buf` and zeroes `*buf`.
/// Safe to call with NULL or an already-empty `FfiBuf` (no-op).
///
/// # Safety
/// `buf` must be null or point to writable, aligned storage for one `FfiBuf`
/// containing either `{ NULL, 0 }` or a live descriptor produced by this
/// library that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_free(buf: *mut FfiBuf) {
    let _ = catch_unwind(|| unsafe { FfiBuf::free(buf) });
}

/// Writes a branch name or unique detached commit abbreviation using core.abbrev
/// (default seven digits). Returns its byte length, -1 on lookup/argument failure,
/// -2 when the buffer is too small, or -3 on a caught Rust panic. Unborn HEAD is unavailable.
/// Repository discovery starts at `path` and searches its parents.
/// `capacity` includes the NUL terminator. Output is NUL-terminated only on success;
/// discard output on failure.
///
/// # Safety
/// `path` must point to a readable NUL-terminated filesystem path.
/// Unix accepts raw path bytes; other targets require UTF-8.
/// `out` must point to `capacity` writable bytes. The regions must not overlap,
/// and callers must keep them valid throughout the call. Null pointers are rejected.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_branch(
    path: *const c_char,
    out: *mut c_char,
    capacity: usize,
) -> i32 {
    if path.is_null() || out.is_null() {
        return LOOKUP_FAILED;
    }
    catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = match filesystem_path(path) {
            Ok(path) => path,
            Err(_) => return LOOKUP_FAILED,
        };
        let name = match git::branch(path) {
            Ok(name) => name,
            Err(_) => return LOOKUP_FAILED,
        };
        if name.len() >= capacity || name.len() > i32::MAX as usize {
            return BUFFER_TOO_SMALL;
        }
        unsafe {
            std::ptr::copy_nonoverlapping(name.as_ptr(), out.cast::<u8>(), name.len());
            out.add(name.len()).write(0);
        }
        name.len() as i32
    })
    .unwrap_or(PANICKED)
}

/// Writes the branch name and repository-wide file/upstream counts. Return codes
/// and branch buffer rules match `ffi_git_branch`. Unborn branches are supported.
/// Ahead/behind are zero without a usable upstream; this never fetches remotes.
/// Both outputs are written only on success and must be discarded on failure.
///
/// # Safety
/// `path`, `out`, and `capacity` follow `ffi_git_branch`'s requirements.
/// `counts` must point to writable, aligned storage for one `GitCounts`.
/// All three regions must be non-overlapping and valid throughout the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_status(
    path: *const c_char,
    out: *mut c_char,
    capacity: usize,
    counts: *mut GitCounts,
) -> i32 {
    if path.is_null() || out.is_null() || counts.is_null() {
        return LOOKUP_FAILED;
    }
    catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = match filesystem_path(path) {
            Ok(path) => path,
            Err(_) => return LOOKUP_FAILED,
        };
        let (name, status) = match git::status(path) {
            Ok(status) => status,
            Err(_) => return LOOKUP_FAILED,
        };
        if name.len() >= capacity || name.len() > i32::MAX as usize {
            return BUFFER_TOO_SMALL;
        }
        unsafe {
            std::ptr::copy_nonoverlapping(name.as_ptr(), out.cast::<u8>(), name.len());
            out.add(name.len()).write(0);
            counts.write(status);
        }
        name.len() as i32
    })
    .unwrap_or(PANICKED)
}

/// Discovers the Git repository containing `path` and writes a MessagePack
/// `{ root, git_dir, bare }` descriptor into `out`. Returns `0` on success,
/// `-1` on lookup/argument failure, or `-3` on a caught Rust panic. On failure,
/// `*out` is zeroed when non-null.
///
/// # Safety
/// `path` must point to a readable NUL-terminated filesystem path.
/// `out` must point to writable, aligned storage for one `FfiBuf`.
/// On success, release `*out` once with `ffi_git_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_discover(path: *const c_char, out: *mut FfiBuf) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        git::discover(path).ok()
    });
    unsafe { finish_buf(result, out) }
}

/// Queries HEAD, repository path metadata, upstream, and distinct push target
/// as MessagePack into `out`. Supports bare repos, unborn branches, and
/// detached HEAD. Return codes and ownership follow `ffi_git_discover`.
///
/// # Safety
/// `path`, `out`, and ownership follow `ffi_git_discover`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_head(path: *const c_char, out: *mut FfiBuf) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        git::head(path).ok()
    });
    unsafe { finish_buf(result, out) }
}

/// Queries categorized untracked, unstaged, and staged working-tree/index
/// changes as MessagePack into `out`. Bare repositories return empty arrays.
/// Return codes and ownership follow `ffi_git_discover`.
///
/// # Safety
/// `path`, `out`, and ownership follow `ffi_git_discover`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_changes(path: *const c_char, out: *mut FfiBuf) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        git::changes(path).ok()
    });
    unsafe { finish_buf(result, out) }
}

/// Queries stash entries as MessagePack into `out`. Return codes and ownership
/// follow `ffi_git_discover`.
///
/// # Safety
/// `path`, `out`, and ownership follow `ffi_git_discover`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_stashes(path: *const c_char, out: *mut FfiBuf) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        git::stashes(path).ok()
    });
    unsafe { finish_buf(result, out) }
}

/// Walks commits reachable from `include_ref` (defaults to `"HEAD"` when null
/// or empty), optionally excluding `exclude_ref`, up to `limit` (default 500
/// when 0), writing MessagePack into `out`. Return codes and ownership follow
/// `ffi_git_discover`.
///
/// # Safety
/// `path`, `out`, and ownership follow `ffi_git_discover`.
/// `include_ref` and `exclude_ref`, when non-null, must be valid NUL-terminated UTF-8 strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_revwalk(
    path: *const c_char,
    include_ref: *const c_char,
    exclude_ref: *const c_char,
    limit: usize,
    out: *mut FfiBuf,
) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        let include = if include_ref.is_null() {
            None
        } else {
            Some(unsafe { CStr::from_ptr(include_ref) }.to_str().ok()?)
        };
        let exclude = if exclude_ref.is_null() {
            None
        } else {
            Some(unsafe { CStr::from_ptr(exclude_ref) }.to_str().ok()?)
        };
        git::revwalk(path, include, exclude, limit).ok()
    });
    unsafe { finish_buf(result, out) }
}

/// Queries a structured single-file diff as MessagePack into `out` using
/// literal path matching (`disable_pathspec_match(true)`). `staged != 0` diffs
/// `HEAD -> index`; `staged == 0` diffs `index -> workdir`. `old_path` may be
/// null or empty. `max_bytes == 0` uses the default limit (256 KiB). Return
/// codes and ownership follow `ffi_git_discover`.
///
/// # Safety
/// `path` and `file_path` must be valid NUL-terminated byte strings.
/// `old_path`, if non-null, must be a valid NUL-terminated byte string.
/// `out` and ownership follow `ffi_git_discover`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_diff_file(
    path: *const c_char,
    file_path: *const c_char,
    old_path: *const c_char,
    staged: i32,
    max_bytes: usize,
    out: *mut FfiBuf,
) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() || file_path.is_null() {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        let file_path = unsafe { CStr::from_ptr(file_path) }.to_bytes();
        let old_path = if old_path.is_null() {
            None
        } else {
            Some(unsafe { CStr::from_ptr(old_path) }.to_bytes())
        };
        git::diff_file(path, file_path, old_path, staged != 0, max_bytes).ok()
    });
    unsafe { finish_buf(result, out) }
}

/// Computes the current workdir and index content/mode fingerprint for
/// `file_path` as MessagePack into `out`. Used for stale-diff checks before
/// partial staging, unstaging, or discarding. Return codes and ownership follow
/// `ffi_git_discover`.
///
/// # Safety
/// `path` and `file_path` must be valid NUL-terminated byte strings.
/// `out` and ownership follow `ffi_git_discover`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_file_fingerprint_v1(
    path: *const c_char,
    file_path: *const c_char,
    out: *mut FfiBuf,
) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() || file_path.is_null() {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        let file_path = unsafe { CStr::from_ptr(file_path) }.to_bytes();
        git::file_fingerprint_v1(path, file_path).ok()
    });
    unsafe { finish_buf(result, out) }
}

/// Queries an enriched structured single-file diff as MessagePack into `out`.
/// Adds per-line explicit `eol`, file modes, `is_symlink`/`is_dir`/`mode_only`
/// flags, untracked-file synthetic diffs (`untracked != 0 && staged == 0`),
/// configurable `context_lines`, and a staleness `fingerprint`. Return codes
/// and ownership follow `ffi_git_discover`.
///
/// # Safety
/// `path` and `file_path` must be valid NUL-terminated byte strings.
/// `old_path`, if non-null, must be a valid NUL-terminated byte string.
/// `out` and ownership follow `ffi_git_discover`.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn ffi_git_diff_file_v1(
    path: *const c_char,
    file_path: *const c_char,
    old_path: *const c_char,
    staged: i32,
    untracked: i32,
    context_lines: u32,
    max_bytes: usize,
    out: *mut FfiBuf,
) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() || file_path.is_null() {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        let file_path = unsafe { CStr::from_ptr(file_path) }.to_bytes();
        let old_path = if old_path.is_null() {
            None
        } else {
            Some(unsafe { CStr::from_ptr(old_path) }.to_bytes())
        };
        git::diff_file_v1(
            path,
            file_path,
            old_path,
            staged != 0,
            untracked != 0,
            context_lines,
            max_bytes,
        )
        .ok()
    });
    unsafe { finish_buf(result, out) }
}

/// Stages a batch of raw repository-relative paths (encoded as a MessagePack
/// array of byte strings) in one index lock and write. Encodes
/// `{ ok, count, [error] }` into `out`. Return codes and ownership follow
/// `ffi_git_discover`.
///
/// # Safety
/// `path` must be a valid NUL-terminated path. `paths_mpack` must point to
/// `paths_len` readable bytes (may be null only when `paths_len == 0`).
/// `out` and ownership follow `ffi_git_discover`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_stage_paths_v1(
    path: *const c_char,
    paths_mpack: *const u8,
    paths_len: usize,
    out: *mut FfiBuf,
) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() || (paths_mpack.is_null() && paths_len > 0) {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        let slice = if paths_len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(paths_mpack, paths_len) }
        };
        git::stage_paths_v1(path, slice).ok()
    });
    unsafe { finish_buf(result, out) }
}

/// Stages all unstaged tracked modifications/deletions, conflicts, and
/// untracked files in one index lock and write. Encodes
/// `{ ok, count, [error] }` into `out`.
///
/// # Safety
/// `path`, `out`, and ownership follow `ffi_git_discover`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_stage_all_v1(path: *const c_char, out: *mut FfiBuf) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        git::stage_all_v1(path).ok()
    });
    unsafe { finish_buf(result, out) }
}

/// Unstages a batch of raw repository-relative paths (encoded as a MessagePack
/// array of byte strings) in one index lock and write. Handles unborn HEAD by
/// removing paths from the index. Encodes `{ ok, count, [error] }` into `out`.
///
/// # Safety
/// `path`, `paths_mpack`, `paths_len`, `out`, and ownership follow
/// `ffi_git_stage_paths_v1`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_unstage_paths_v1(
    path: *const c_char,
    paths_mpack: *const u8,
    paths_len: usize,
    out: *mut FfiBuf,
) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() || (paths_mpack.is_null() && paths_len > 0) {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        let slice = if paths_len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(paths_mpack, paths_len) }
        };
        git::unstage_paths_v1(path, slice).ok()
    });
    unsafe { finish_buf(result, out) }
}

/// Unstages all staged changes in one index lock and write. Clears the index
/// when HEAD is unborn. Encodes `{ ok, count, [error] }` into `out`.
///
/// # Safety
/// `path`, `out`, and ownership follow `ffi_git_discover`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_unstage_all_v1(path: *const c_char, out: *mut FfiBuf) -> i32 {
    if out.is_null() {
        return LOOKUP_FAILED;
    }
    if path.is_null() {
        unsafe { out.write(FfiBuf::EMPTY) };
        return LOOKUP_FAILED;
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        git::unstage_all_v1(path).ok()
    });
    unsafe { finish_buf(result, out) }
}
