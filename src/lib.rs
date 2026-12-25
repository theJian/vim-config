//! This library provides Rust Git discovery and structured queries to Neovim
//! through LuaJIT FFI. Lua callers use `require('ffi.git')` to run lookups in
//! libuv workers and receive results on Neovim's main loop.
//!
//! `ffi_git_branch` and `ffi_git_status` write into caller-owned buffers.
//! Structured queries (`ffi_git_discover`, `ffi_git_head`, `ffi_git_changes`,
//! `ffi_git_stashes`, `ffi_git_revwalk`, and `ffi_git_diff_file`) return
//! Rust-allocated `#[repr(C)]` structs passed across worker threads by pointer
//! and released on the main thread with their matching `ffi_git_free_*` call.
//!
//! Build with `cargo build --release` before importing the Lua wrapper, and
//! restart Neovim after building or replacing the library.

mod git;

pub use git::{
    GitChanges, GitCommitEntry, GitCounts, GitDiffFile, GitDiffHunk, GitDiffLine, GitDiscover,
    GitFileEntry, GitHead, GitRefInfo, GitRevwalk, GitStashEntry, GitStashes, GitStr,
};

use std::ffi::{CStr, c_char};
use std::panic::catch_unwind;
use std::path::Path;

const OK: i32 = 0;
const LOOKUP_FAILED: i32 = -1;
const BUFFER_TOO_SMALL: i32 = -2;
const PANICKED: i32 = -3;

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

unsafe fn write_status(out_status: *mut i32, code: i32) {
    if !out_status.is_null() {
        unsafe { out_status.write(code) };
    }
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

/// Discovers the Git repository containing `path` and returns a Rust-allocated
/// `GitDiscover`. Writes `0` on success, `-1` on lookup/argument failure, or
/// `-3` on a caught panic to `out_status` when non-null. Returns null on error.
///
/// # Safety
/// `path` must point to a readable NUL-terminated filesystem path.
/// `out_status`, when non-null, must point to writable aligned storage for one `i32`.
/// Non-null return pointers must be released once with `ffi_git_free_discover`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_discover(
    path: *const c_char,
    out_status: *mut i32,
) -> *mut GitDiscover {
    if path.is_null() {
        unsafe { write_status(out_status, LOOKUP_FAILED) };
        return std::ptr::null_mut();
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        git::discover(path).ok()
    });
    match result {
        Ok(Some(ptr)) => {
            unsafe { write_status(out_status, OK) };
            ptr
        }
        Ok(None) => {
            unsafe { write_status(out_status, LOOKUP_FAILED) };
            std::ptr::null_mut()
        }
        Err(_) => {
            unsafe { write_status(out_status, PANICKED) };
            std::ptr::null_mut()
        }
    }
}

/// Releases a `GitDiscover` returned by `ffi_git_discover`. Null is a no-op.
///
/// # Safety
/// `ptr` must be null or a live pointer previously returned by `ffi_git_discover`
/// that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_free_discover(ptr: *mut GitDiscover) {
    let _ = catch_unwind(|| unsafe { git::free_discover(ptr) });
}

/// Queries HEAD, repository path metadata, upstream, and distinct push target.
/// Supports bare repos, unborn branches, and detached HEAD. Status codes and
/// ownership follow `ffi_git_discover`.
///
/// # Safety
/// `path` and `out_status` follow `ffi_git_discover`.
/// Non-null return pointers must be released once with `ffi_git_free_head`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_head(path: *const c_char, out_status: *mut i32) -> *mut GitHead {
    if path.is_null() {
        unsafe { write_status(out_status, LOOKUP_FAILED) };
        return std::ptr::null_mut();
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        git::head(path).ok()
    });
    match result {
        Ok(Some(ptr)) => {
            unsafe { write_status(out_status, OK) };
            ptr
        }
        Ok(None) => {
            unsafe { write_status(out_status, LOOKUP_FAILED) };
            std::ptr::null_mut()
        }
        Err(_) => {
            unsafe { write_status(out_status, PANICKED) };
            std::ptr::null_mut()
        }
    }
}

/// Releases a `GitHead` returned by `ffi_git_head`. Null is a no-op.
///
/// # Safety
/// `ptr` must be null or a live pointer previously returned by `ffi_git_head`
/// that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_free_head(ptr: *mut GitHead) {
    let _ = catch_unwind(|| unsafe { git::free_head(ptr) });
}

/// Queries categorized untracked, unstaged, and staged working-tree/index
/// changes. Bare repositories return empty slices. Status codes and ownership
/// follow `ffi_git_discover`.
///
/// # Safety
/// `path` and `out_status` follow `ffi_git_discover`.
/// Non-null return pointers must be released once with `ffi_git_free_changes`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_changes(
    path: *const c_char,
    out_status: *mut i32,
) -> *mut GitChanges {
    if path.is_null() {
        unsafe { write_status(out_status, LOOKUP_FAILED) };
        return std::ptr::null_mut();
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        git::changes(path).ok()
    });
    match result {
        Ok(Some(ptr)) => {
            unsafe { write_status(out_status, OK) };
            ptr
        }
        Ok(None) => {
            unsafe { write_status(out_status, LOOKUP_FAILED) };
            std::ptr::null_mut()
        }
        Err(_) => {
            unsafe { write_status(out_status, PANICKED) };
            std::ptr::null_mut()
        }
    }
}

/// Releases a `GitChanges` returned by `ffi_git_changes`. Null is a no-op.
///
/// # Safety
/// `ptr` must be null or a live pointer previously returned by `ffi_git_changes`
/// that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_free_changes(ptr: *mut GitChanges) {
    let _ = catch_unwind(|| unsafe { git::free_changes(ptr) });
}

/// Queries stash entries. Status codes and ownership follow `ffi_git_discover`.
///
/// # Safety
/// `path` and `out_status` follow `ffi_git_discover`.
/// Non-null return pointers must be released once with `ffi_git_free_stashes`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_stashes(
    path: *const c_char,
    out_status: *mut i32,
) -> *mut GitStashes {
    if path.is_null() {
        unsafe { write_status(out_status, LOOKUP_FAILED) };
        return std::ptr::null_mut();
    }
    let result = catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = filesystem_path(path).ok()?;
        git::stashes(path).ok()
    });
    match result {
        Ok(Some(ptr)) => {
            unsafe { write_status(out_status, OK) };
            ptr
        }
        Ok(None) => {
            unsafe { write_status(out_status, LOOKUP_FAILED) };
            std::ptr::null_mut()
        }
        Err(_) => {
            unsafe { write_status(out_status, PANICKED) };
            std::ptr::null_mut()
        }
    }
}

/// Releases a `GitStashes` returned by `ffi_git_stashes`. Null is a no-op.
///
/// # Safety
/// `ptr` must be null or a live pointer previously returned by `ffi_git_stashes`
/// that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_free_stashes(ptr: *mut GitStashes) {
    let _ = catch_unwind(|| unsafe { git::free_stashes(ptr) });
}

/// Walks commits reachable from `include_ref` (defaults to `"HEAD"` when null
/// or empty), optionally excluding `exclude_ref`, up to `limit` (default 500
/// when 0). Status codes and ownership follow `ffi_git_discover`.
///
/// # Safety
/// `path` and `out_status` follow `ffi_git_discover`.
/// `include_ref` and `exclude_ref`, when non-null, must be valid NUL-terminated UTF-8 strings.
/// Non-null return pointers must be released once with `ffi_git_free_revwalk`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_revwalk(
    path: *const c_char,
    include_ref: *const c_char,
    exclude_ref: *const c_char,
    limit: usize,
    out_status: *mut i32,
) -> *mut GitRevwalk {
    if path.is_null() {
        unsafe { write_status(out_status, LOOKUP_FAILED) };
        return std::ptr::null_mut();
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
    match result {
        Ok(Some(ptr)) => {
            unsafe { write_status(out_status, OK) };
            ptr
        }
        Ok(None) => {
            unsafe { write_status(out_status, LOOKUP_FAILED) };
            std::ptr::null_mut()
        }
        Err(_) => {
            unsafe { write_status(out_status, PANICKED) };
            std::ptr::null_mut()
        }
    }
}

/// Releases a `GitRevwalk` returned by `ffi_git_revwalk`. Null is a no-op.
///
/// # Safety
/// `ptr` must be null or a live pointer previously returned by `ffi_git_revwalk`
/// that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_free_revwalk(ptr: *mut GitRevwalk) {
    let _ = catch_unwind(|| unsafe { git::free_revwalk(ptr) });
}

/// Queries a structured single-file diff using literal path matching
/// (`disable_pathspec_match(true)`). `staged != 0` diffs `HEAD -> index`;
/// `staged == 0` diffs `index -> workdir`. `old_path` may be null or empty.
/// `max_bytes == 0` uses the default limit (256 KiB). Status codes and ownership
/// follow `ffi_git_discover`.
///
/// # Safety
/// `path` and `file_path` must be valid NUL-terminated byte strings.
/// `old_path`, if non-null, must be a valid NUL-terminated byte string.
/// `out_status` follows `ffi_git_discover`.
/// Non-null return pointers must be released once with `ffi_git_free_diff_file`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_diff_file(
    path: *const c_char,
    file_path: *const c_char,
    old_path: *const c_char,
    staged: i32,
    max_bytes: usize,
    out_status: *mut i32,
) -> *mut GitDiffFile {
    if path.is_null() || file_path.is_null() {
        unsafe { write_status(out_status, LOOKUP_FAILED) };
        return std::ptr::null_mut();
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
    match result {
        Ok(Some(ptr)) => {
            unsafe { write_status(out_status, OK) };
            ptr
        }
        Ok(None) => {
            unsafe { write_status(out_status, LOOKUP_FAILED) };
            std::ptr::null_mut()
        }
        Err(_) => {
            unsafe { write_status(out_status, PANICKED) };
            std::ptr::null_mut()
        }
    }
}

/// Releases a `GitDiffFile` returned by `ffi_git_diff_file`. Null is a no-op.
///
/// # Safety
/// `ptr` must be null or a live pointer previously returned by `ffi_git_diff_file`
/// that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_free_diff_file(ptr: *mut GitDiffFile) {
    let _ = catch_unwind(|| unsafe { git::free_diff_file(ptr) });
}
