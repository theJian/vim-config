//! This library provides Rust Git discovery to Neovim through LuaJIT FFI.
//! Lua callers use `require('ffi.git').status(dir, callback)` to run lookups in
//! workers. The wrapper owns the C ABI buffers, so Rust allocations stay inside
//! the library.
//!
//! Build with `cargo build --release` before importing the Lua wrapper, and
//! restart Neovim after building or replacing the library.

mod git;
mod review;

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

/// Writes a v1 status snapshot. A positive size larger than capacity requests
/// a retry. Records are NUL-delimited byte strings. A lookup failure returns
/// a leading zero byte followed by its diagnostic.
///
/// # Safety
/// path must be a valid NUL-terminated string and out must be a distinct
/// writable region of at least capacity bytes. Both live for the entire call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_snapshot_v1(
    path: *const c_char,
    out: *mut u8,
    capacity: usize,
) -> isize {
    if path.is_null() || out.is_null() {
        return -1;
    }
    catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) };
        let bytes = filesystem_path(path)
            .and_then(review::snapshot)
            .unwrap_or_else(|err| {
                let mut data = b"\0".to_vec();
                data.extend_from_slice(err.message().as_bytes());
                data
            });
        if bytes.len() > isize::MAX as usize {
            return BUFFER_TOO_SMALL as isize;
        }
        if bytes.len() <= capacity {
            unsafe {
                std::ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len());
            }
        }
        bytes.len() as isize
    })
    .unwrap_or(-3)
}

/// Reads a commit, a history page, or blob bytes. Successful output starts
/// with byte 1. An error starts with byte 0 followed by its diagnostic.
/// A return value above capacity gives the required size.
///
/// # Safety
/// All four input pointers must reference valid NUL-terminated strings. out
/// must reference a separate writable allocation of at least capacity bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ffi_git_read_v1(
    dir: *const c_char,
    kind: *const c_char,
    rev: *const c_char,
    path: *const c_char,
    offset: usize,
    out: *mut u8,
    capacity: usize,
) -> isize {
    if [dir, kind, rev, path].iter().any(|p| p.is_null()) || out.is_null() {
        return -1;
    }
    catch_unwind(|| {
        let [dir, kind, rev, path] =
            [dir, kind, rev, path].map(|ptr| unsafe { CStr::from_ptr(ptr) });
        let read = || {
            let text = |s: &CStr| {
                s.to_str()
                    .map(str::to_owned)
                    .map_err(|_| git2::Error::from_str("Invalid revision or request"))
            };
            review::read(
                filesystem_path(dir)?,
                &text(kind)?,
                &text(rev)?,
                filesystem_path(path)?,
                offset,
            )
        };
        let data = read().unwrap_or_else(|e| {
            let mut bytes = vec![0];
            bytes.extend_from_slice(e.message().as_bytes());
            bytes
        });
        if data.len() > isize::MAX as usize {
            return BUFFER_TOO_SMALL as isize;
        }
        if data.len() <= capacity {
            unsafe {
                std::ptr::copy_nonoverlapping(data.as_ptr(), out, data.len());
            }
        }
        data.len() as isize
    })
    .unwrap_or(-3)
}
