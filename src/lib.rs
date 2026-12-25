//! This library provides Rust Git discovery to Neovim through LuaJIT FFI.
//! Lua callers use `require('ffi.git').status(dir, callback)` to run lookups in
//! workers. The wrapper owns the C ABI buffers, so Rust allocations stay inside
//! the library.
//!
//! Build with `cargo build --release` before importing the Lua wrapper, and
//! restart Neovim after building or replacing the library.

mod better_git;
mod git;

pub use git::GitCounts;

use std::ffi::{CStr, c_char};
use std::panic::catch_unwind;
use std::path::Path;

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

unsafe fn write_json_output(
    json: &str,
    out: *mut c_char,
    capacity: usize,
    out_needed: *mut usize,
) -> i32 {
    let needed = json.len().saturating_add(1);
    if !out_needed.is_null() {
        unsafe { out_needed.write(needed) };
    }
    if json.len() >= capacity || json.len() > i32::MAX as usize {
        return BUFFER_TOO_SMALL;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(json.as_ptr(), out.cast::<u8>(), json.len());
        out.add(json.len()).write(0);
    }
    json.len() as i32
}

/// Discovers the Git repository containing `path` and writes a JSON object
/// `{ "root", "git_dir", "bare" }` into `out`. On `BUFFER_TOO_SMALL` (-2),
/// writes the required byte count (including NUL) to `out_needed` when non-null.
/// Returns byte length excluding NUL, -1 on failure, -2 on small buffer, or -3 on panic.
///
/// # Safety
/// `path` must be a valid NUL-terminated filesystem path. `out` must point to
/// `capacity` writable bytes. `out_needed`, if non-null, must point to writable
/// aligned storage for one `usize`. Regions must not overlap.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_discover_v1(
    path: *const c_char,
    out: *mut c_char,
    capacity: usize,
    out_needed: *mut usize,
) -> i32 {
    if path.is_null() || (out.is_null() && capacity > 0) {
        return LOOKUP_FAILED;
    }
    catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = match filesystem_path(path) {
            Ok(path) => path,
            Err(_) => return LOOKUP_FAILED,
        };
        let json = match better_git::discover(path) {
            Ok(json) => json,
            Err(_) => return LOOKUP_FAILED,
        };
        unsafe { write_json_output(&json, out, capacity, out_needed) }
    })
    .unwrap_or(PANICKED)
}

/// Writes structured repository status JSON into `out`. Supports bare repos,
/// unborn branches, detached HEAD, upstream/push targets, categorized file
/// entries, stashes, unpulled/unpushed commits, and recent commits.
/// `max_recent == 0` uses the default limit (10).
/// Return codes and `out_needed` follow `ffi_git_discover_v1`.
///
/// # Safety
/// Same pointer validity and non-overlap requirements as `ffi_git_discover_v1`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_status_v1(
    path: *const c_char,
    max_recent: usize,
    out: *mut c_char,
    capacity: usize,
    out_needed: *mut usize,
) -> i32 {
    if path.is_null() || (out.is_null() && capacity > 0) {
        return LOOKUP_FAILED;
    }
    catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = match filesystem_path(path) {
            Ok(path) => path,
            Err(_) => return LOOKUP_FAILED,
        };
        let json = match better_git::status(path, max_recent) {
            Ok(json) => json,
            Err(_) => return LOOKUP_FAILED,
        };
        unsafe { write_json_output(&json, out, capacity, out_needed) }
    })
    .unwrap_or(PANICKED)
}

/// Writes structured single-file diff JSON into `out`. Uses literal path
/// matching (`disable_pathspec_match(true)`). `staged != 0` diffs `HEAD -> index`;
/// `staged == 0` diffs `index -> workdir`. `old_path` may be null or empty.
/// `max_bytes == 0` uses the default limit (256 KiB).
/// Return codes and `out_needed` follow `ffi_git_discover_v1`.
///
/// # Safety
/// `path` and `file_path` must be valid NUL-terminated byte strings.
/// `old_path`, if non-null, must be a valid NUL-terminated byte string.
/// `out` and `out_needed` follow `ffi_git_discover_v1`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_diff_file_v1(
    path: *const c_char,
    file_path: *const c_char,
    old_path: *const c_char,
    staged: i32,
    max_bytes: usize,
    out: *mut c_char,
    capacity: usize,
    out_needed: *mut usize,
) -> i32 {
    if path.is_null() || file_path.is_null() || (out.is_null() && capacity > 0) {
        return LOOKUP_FAILED;
    }
    catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let path = match filesystem_path(path) {
            Ok(path) => path,
            Err(_) => return LOOKUP_FAILED,
        };
        let file_path = unsafe { CStr::from_ptr(file_path) }.to_bytes();
        let old_path = if old_path.is_null() {
            None
        } else {
            Some(unsafe { CStr::from_ptr(old_path) }.to_bytes())
        };
        let json = match better_git::diff_file(path, file_path, old_path, staged != 0, max_bytes) {
            Ok(json) => json,
            Err(_) => return LOOKUP_FAILED,
        };
        unsafe { write_json_output(&json, out, capacity, out_needed) }
    })
    .unwrap_or(PANICKED)
}
