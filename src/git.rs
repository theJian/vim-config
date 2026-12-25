//! Repository discovery, branch/status summaries, and generic structured Git
//! queries (head, working-tree changes, stashes, revwalk, and single-file diff).
//! Lookups run synchronously; Lua wrappers execute them in libuv workers.
//! Structured queries return Rust-allocated `#[repr(C)]` structs backed by
//! contiguous byte arenas so Lua reads fields directly after an 8-byte pointer
//! handoff and releases each allocation with its matching `free_*` function.

use git2::{
    Branch, BranchType, Commit, Delta, DiffFindOptions, DiffOptions, Error, ErrorCode, FileMode,
    ObjectType, Oid, Patch, Repository, Sort, Status, StatusOptions,
};
use std::collections::HashSet;
use std::fs::File;
use std::io::Read;
use std::path::Path;

const DEFAULT_MAX_REVWALK: usize = 500;
const DEFAULT_MAX_DIFF_BYTES: usize = 256 * 1024;
const BINARY_SNIFF_BYTES: usize = 8000;

const STATUS_MODIFIED: u8 = 0;
const STATUS_NEW: u8 = 1;
const STATUS_DELETED: u8 = 2;
const STATUS_RENAMED: u8 = 3;
const STATUS_COPIED: u8 = 4;
const STATUS_TYPECHANGE: u8 = 5;
const STATUS_CONFLICT: u8 = 6;

const HEAD_KIND_BRANCH: u8 = 0;
const HEAD_KIND_DETACHED: u8 = 1;
const HEAD_KIND_UNBORN: u8 = 2;

const HEX_DIGITS: &[u8; 16] = b"0123456789abcdef";

// Distinct non-null sentinel address for present-but-empty strings (`Some("")`),
// reserving `ptr == null` strictly for absent optional strings (`None`).
static EMPTY_BYTE: u8 = 0;

pub(crate) fn branch(directory: &Path) -> Result<Vec<u8>, Error> {
    let repo = Repository::discover(directory)?;
    branch_name(&repo)
}

fn branch_name(repo: &Repository) -> Result<Vec<u8>, Error> {
    let head = repo.head()?;
    if repo.head_detached()? {
        Ok(head.peel(ObjectType::Commit)?.short_id()?.to_vec())
    } else {
        Ok(head.shorthand_bytes().to_vec())
    }
}

/// Caller-owned counts shared with LuaJIT through the C ABI.
#[repr(C)]
#[derive(Default)]
pub struct GitCounts {
    pub tracked: usize,
    pub untracked: usize,
    pub ahead: usize,
    pub behind: usize,
    pub conflicts: usize,
}

pub(crate) fn status(directory: &Path) -> Result<(Vec<u8>, GitCounts), Error> {
    let repo = Repository::discover(directory)?;
    let name = match branch_name(&repo) {
        Ok(name) => name,
        Err(err) if err.code() == ErrorCode::UnbornBranch => repo
            .find_reference("HEAD")?
            .symbolic_target_bytes()
            .and_then(|name| name.strip_prefix(b"refs/heads/"))
            .ok_or(err)?
            .to_vec(),
        Err(err) => return Err(err),
    };
    let mut counts = GitCounts::default();
    let mut options = StatusOptions::new();
    options
        .include_untracked(true)
        .recurse_untracked_dirs(true)
        .include_ignored(false)
        .renames_head_to_index(true)
        .renames_index_to_workdir(true);
    for entry in repo.statuses(Some(&mut options))?.iter() {
        let flags = entry.status();
        // One status entry covers both index and worktree changes to a file.
        // Conflicts take precedence so they never also increase tracked counts.
        if flags.is_conflicted() {
            counts.conflicts += 1;
        } else if flags == Status::WT_NEW {
            counts.untracked += 1;
        } else if flags != Status::CURRENT && !flags.is_ignored() {
            counts.tracked += 1;
        }
    }
    // Missing upstreams (and detached/unborn HEADs) must not hide file counts.
    let upstream = repo
        .head()
        .ok()
        .filter(|head| head.is_branch())
        .and_then(|head| {
            let local = head.target()?;
            let upstream = Branch::wrap(head).upstream().ok()?.get().target()?;
            repo.graph_ahead_behind(local, upstream).ok()
        });
    if let Some((ahead, behind)) = upstream {
        counts.ahead = ahead;
        counts.behind = behind;
    }
    Ok((name, counts))
}

/// Borrowed byte slice valid until the owning result struct is freed.
#[repr(C)]
#[derive(Copy, Clone)]
pub struct GitStr {
    pub ptr: *const u8,
    pub len: usize,
}

impl GitStr {
    const NULL: Self = Self {
        ptr: std::ptr::null(),
        len: 0,
    };

    const EMPTY: Self = Self {
        ptr: &EMPTY_BYTE,
        len: 0,
    };
}

/// Owns a heap-allocated slice using a raw pointer so moving the wrapper into
/// a `Box` cannot invalidate pointers borrowed into the allocation.
struct OwnedSlice<T> {
    ptr: *mut T,
    len: usize,
}

impl<T> OwnedSlice<T> {
    fn from_vec(v: Vec<T>) -> Self {
        if v.is_empty() {
            return Self {
                ptr: std::ptr::null_mut(),
                len: 0,
            };
        }
        let len = v.len();
        let boxed = v.into_boxed_slice();
        let ptr = Box::into_raw(boxed).cast::<T>();
        Self { ptr, len }
    }

    fn as_ptr(&self) -> *const T {
        self.ptr.cast_const()
    }
}

impl<T> Drop for OwnedSlice<T> {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe {
                drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(
                    self.ptr, self.len,
                )));
            }
        }
    }
}

#[derive(Copy, Clone)]
struct Span {
    off: usize,
    len: usize,
}

impl Span {
    const NONE: Self = Self {
        off: usize::MAX,
        len: 0,
    };

    const EMPTY: Self = Self { off: 0, len: 0 };
}

struct ByteArena {
    bytes: Vec<u8>,
}

impl ByteArena {
    fn new() -> Self {
        Self { bytes: Vec::new() }
    }

    fn push_bytes(&mut self, data: &[u8]) -> Span {
        if data.is_empty() {
            return Span::EMPTY;
        }
        let off = self.bytes.len();
        self.bytes.extend_from_slice(data);
        Span {
            off,
            len: data.len(),
        }
    }

    fn push_str(&mut self, s: &str) -> Span {
        self.push_bytes(s.as_bytes())
    }

    fn push_opt_bytes(&mut self, data: Option<&[u8]>) -> Span {
        match data {
            Some(bytes) => self.push_bytes(bytes),
            None => Span::NONE,
        }
    }

    fn push_oid(&mut self, oid: Oid) -> Span {
        let off = self.bytes.len();
        for &byte in oid.as_bytes() {
            self.bytes.push(HEX_DIGITS[(byte >> 4) as usize]);
            self.bytes.push(HEX_DIGITS[(byte & 0x0f) as usize]);
        }
        Span {
            off,
            len: self.bytes.len() - off,
        }
    }

    fn freeze(self) -> OwnedSlice<u8> {
        OwnedSlice::from_vec(self.bytes)
    }
}

fn resolve_span(base: *const u8, span: Span) -> GitStr {
    if span.off == usize::MAX {
        GitStr::NULL
    } else if span.len == 0 {
        GitStr::EMPTY
    } else {
        GitStr {
            ptr: unsafe { base.add(span.off) },
            len: span.len,
        }
    }
}

/// Repository discovery result allocated by Rust and freed via `free_discover`.
#[repr(C)]
pub struct GitDiscover {
    pub root: GitStr,
    pub git_dir: GitStr,
    pub bare: u8,
}

#[repr(C)]
struct OwnedDiscover {
    c: GitDiscover,
    _arena: OwnedSlice<u8>,
}

/// Upstream or push target metadata embedded inside `GitHead`.
#[repr(C)]
pub struct GitRefInfo {
    pub present: u8,
    pub name: GitStr,
    pub oid: GitStr,
    pub ahead: usize,
    pub behind: usize,
}

impl GitRefInfo {
    const ABSENT: Self = Self {
        present: 0,
        name: GitStr::NULL,
        oid: GitStr::NULL,
        ahead: 0,
        behind: 0,
    };
}

/// Repository HEAD, upstream, and push target snapshot allocated by Rust.
#[repr(C)]
pub struct GitHead {
    pub root: GitStr,
    pub git_dir: GitStr,
    pub bare: u8,
    pub head_kind: u8,
    pub head_name: GitStr,
    pub head_oid: GitStr,
    pub head_short_oid: GitStr,
    pub head_subject: GitStr,
    pub upstream: GitRefInfo,
    pub push: GitRefInfo,
}

#[repr(C)]
struct OwnedHead {
    c: GitHead,
    _arena: OwnedSlice<u8>,
}

/// Single categorized file entry inside `GitChanges`.
#[repr(C)]
pub struct GitFileEntry {
    pub path: GitStr,
    pub old_path: GitStr,
    pub status: u8,
    pub binary: u8,
    pub submodule: u8,
}

/// Categorized untracked, unstaged, and staged entries allocated by Rust.
#[repr(C)]
pub struct GitChanges {
    pub untracked: *const GitFileEntry,
    pub untracked_len: usize,
    pub unstaged: *const GitFileEntry,
    pub unstaged_len: usize,
    pub staged: *const GitFileEntry,
    pub staged_len: usize,
}

#[repr(C)]
struct OwnedChanges {
    c: GitChanges,
    _arena: OwnedSlice<u8>,
    _untracked: OwnedSlice<GitFileEntry>,
    _unstaged: OwnedSlice<GitFileEntry>,
    _staged: OwnedSlice<GitFileEntry>,
}

/// Single stash entry inside `GitStashes`.
#[repr(C)]
pub struct GitStashEntry {
    pub index: usize,
    pub oid: GitStr,
    pub short_oid: GitStr,
    pub message: GitStr,
}

/// Stash list allocated by Rust and freed via `free_stashes`.
#[repr(C)]
pub struct GitStashes {
    pub entries: *const GitStashEntry,
    pub len: usize,
}

#[repr(C)]
struct OwnedStashes {
    c: GitStashes,
    _arena: OwnedSlice<u8>,
    _entries: OwnedSlice<GitStashEntry>,
}

/// Single commit summary inside `GitRevwalk`.
#[repr(C)]
pub struct GitCommitEntry {
    pub oid: GitStr,
    pub short_oid: GitStr,
    pub subject: GitStr,
}

/// Revwalk commit list allocated by Rust and freed via `free_revwalk`.
#[repr(C)]
pub struct GitRevwalk {
    pub entries: *const GitCommitEntry,
    pub len: usize,
}

#[repr(C)]
struct OwnedRevwalk {
    c: GitRevwalk,
    _arena: OwnedSlice<u8>,
    _entries: OwnedSlice<GitCommitEntry>,
}

/// Single diff line stored in the flat `GitDiffFile.lines` array.
#[repr(C)]
pub struct GitDiffLine {
    pub content: GitStr,
    pub old_lineno: u32,
    pub new_lineno: u32,
    pub origin: u8,
    pub has_old_lineno: u8,
    pub has_new_lineno: u8,
}

/// Single diff hunk referencing a slice of `GitDiffFile.lines`.
#[repr(C)]
pub struct GitDiffHunk {
    pub header: GitStr,
    pub old_start: u32,
    pub old_lines: u32,
    pub new_start: u32,
    pub new_lines: u32,
    pub lines_offset: usize,
    pub lines_len: usize,
}

/// Structured single-file diff allocated by Rust and freed via `free_diff_file`.
#[repr(C)]
pub struct GitDiffFile {
    pub path: GitStr,
    pub old_path: GitStr,
    pub status: u8,
    pub binary: u8,
    pub submodule: u8,
    pub truncated: u8,
    pub total_lines: usize,
    pub hunks: *const GitDiffHunk,
    pub hunks_len: usize,
    pub lines: *const GitDiffLine,
    pub lines_len: usize,
}

#[repr(C)]
struct OwnedDiffFile {
    c: GitDiffFile,
    _arena: OwnedSlice<u8>,
    _hunks: OwnedSlice<GitDiffHunk>,
    _lines: OwnedSlice<GitDiffLine>,
}

fn canonical_path_string(path: &Path) -> String {
    let resolved = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let text = resolved.to_string_lossy().into_owned();
    if text.len() > 1 {
        text.trim_end_matches('/').to_string()
    } else {
        text
    }
}

fn repo_root_string(repo: &Repository) -> String {
    if repo.is_bare() {
        canonical_path_string(repo.path())
    } else {
        canonical_path_string(repo.workdir().unwrap_or_else(|| repo.path()))
    }
}

fn push_short_oid(arena: &mut ByteArena, repo: &Repository, oid: Oid) -> Span {
    if let Ok(obj) = repo.find_object(oid, None)
        && let Ok(short) = obj.short_id()
    {
        return arena.push_bytes(&short);
    }
    let full = oid.to_string();
    arena.push_bytes(&full.as_bytes()[..full.len().min(7)])
}

fn push_commit_summary(arena: &mut ByteArena, commit: &Commit<'_>) -> Span {
    match commit.summary_bytes() {
        Some(bytes) => arena.push_bytes(bytes),
        None => Span::EMPTY,
    }
}

fn path_bytes_to_string(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

fn bytes_to_path(bytes: &[u8]) -> &Path {
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        Path::new(std::ffi::OsStr::from_bytes(bytes))
    }
    #[cfg(not(unix))]
    {
        let s = std::str::from_utf8(bytes).unwrap_or("");
        Path::new(s)
    }
}

fn delta_status_code(status: Delta) -> u8 {
    match status {
        Delta::Added | Delta::Untracked => STATUS_NEW,
        Delta::Deleted => STATUS_DELETED,
        Delta::Modified => STATUS_MODIFIED,
        Delta::Renamed => STATUS_RENAMED,
        Delta::Copied => STATUS_COPIED,
        Delta::Typechange => STATUS_TYPECHANGE,
        Delta::Conflicted => STATUS_CONFLICT,
        _ => STATUS_MODIFIED,
    }
}

fn is_binary_workdir_file(repo: &Repository, rel_path: &[u8]) -> bool {
    let Some(workdir) = repo.workdir() else {
        return false;
    };
    let full = workdir.join(bytes_to_path(rel_path));
    let Ok(meta) = std::fs::symlink_metadata(&full) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    let Ok(mut file) = File::open(&full) else {
        return false;
    };
    let mut buf = [0u8; BINARY_SNIFF_BYTES];
    match file.read(&mut buf) {
        Ok(n) => buf[..n].contains(&0),
        Err(_) => false,
    }
}

fn is_binary_index_or_head(repo: &Repository, delta: Option<&git2::DiffDelta<'_>>) -> bool {
    let Some(delta) = delta else {
        return false;
    };
    if delta.flags().is_binary() {
        return true;
    }
    let new_id = delta.new_file().id();
    if !new_id.is_zero()
        && let Ok(blob) = repo.find_blob(new_id)
        && blob.is_binary()
    {
        return true;
    }
    let old_id = delta.old_file().id();
    if !old_id.is_zero()
        && let Ok(blob) = repo.find_blob(old_id)
        && blob.is_binary()
    {
        return true;
    }
    false
}

fn collect_submodule_paths(repo: &Repository) -> HashSet<Vec<u8>> {
    let mut set = HashSet::new();
    if let Ok(submodules) = repo.submodules() {
        for sm in submodules {
            set.insert(sm.path().as_os_str().as_encoded_bytes().to_vec());
        }
    }
    set
}

fn delta_is_submodule(
    delta: Option<&git2::DiffDelta<'_>>,
    path_bytes: &[u8],
    submodules: &HashSet<Vec<u8>>,
) -> bool {
    if submodules.contains(path_bytes) {
        return true;
    }
    if let Some(d) = delta {
        return d.new_file().mode() == FileMode::Commit || d.old_file().mode() == FileMode::Commit;
    }
    false
}

struct FileEntry {
    path: Vec<u8>,
    old_path: Option<Vec<u8>>,
    status: u8,
    binary: bool,
    submodule: bool,
}

struct RawRefInfo {
    name: Span,
    oid: Span,
    ahead: usize,
    behind: usize,
}

fn resolve_push_target(
    repo: &Repository,
    arena: &mut ByteArena,
    branch_name: &str,
    upstream_name: Option<&str>,
    local_oid: Option<Oid>,
) -> Option<RawRefInfo> {
    let config = repo.config().ok()?;
    let push_remote = config
        .get_string(&format!("branch.{branch_name}.pushRemote"))
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| {
            config
                .get_string("remote.pushDefault")
                .ok()
                .filter(|s| !s.is_empty())
        })
        .or_else(|| {
            config
                .get_string(&format!("branch.{branch_name}.remote"))
                .ok()
                .filter(|s| !s.is_empty() && s != ".")
        })?;
    let push_name = format!("{push_remote}/{branch_name}");
    if upstream_name == Some(push_name.as_str()) {
        return None;
    }
    let ref_name = format!("refs/remotes/{push_name}");
    let target_oid = repo
        .find_reference(&ref_name)
        .ok()
        .and_then(|r| r.peel_to_commit().ok())
        .map(|c| c.id());
    let (ahead, behind) = match (local_oid, target_oid) {
        (Some(l), Some(t)) => repo.graph_ahead_behind(l, t).unwrap_or((0, 0)),
        _ => (0, 0),
    };
    Some(RawRefInfo {
        name: arena.push_str(&push_name),
        oid: target_oid.map(|o| arena.push_oid(o)).unwrap_or(Span::EMPTY),
        ahead,
        behind,
    })
}

fn materialize_ref_info(base: *const u8, info: Option<RawRefInfo>) -> GitRefInfo {
    match info {
        None => GitRefInfo::ABSENT,
        Some(r) => GitRefInfo {
            present: 1,
            name: resolve_span(base, r.name),
            oid: resolve_span(base, r.oid),
            ahead: r.ahead,
            behind: r.behind,
        },
    }
}

fn pack_file_entries(entries: Vec<FileEntry>, arena: &mut ByteArena) -> Vec<RawFileEntry> {
    let mut raw = Vec::with_capacity(entries.len());
    for entry in entries {
        raw.push(RawFileEntry {
            path: arena.push_bytes(&entry.path),
            old_path: arena.push_opt_bytes(entry.old_path.as_deref()),
            status: entry.status,
            binary: u8::from(entry.binary),
            submodule: u8::from(entry.submodule),
        });
    }
    raw
}

struct RawFileEntry {
    path: Span,
    old_path: Span,
    status: u8,
    binary: u8,
    submodule: u8,
}

fn materialize_file_entries(base: *const u8, raw: Vec<RawFileEntry>) -> OwnedSlice<GitFileEntry> {
    let mut out = Vec::with_capacity(raw.len());
    for entry in raw {
        out.push(GitFileEntry {
            path: resolve_span(base, entry.path),
            old_path: resolve_span(base, entry.old_path),
            status: entry.status,
            binary: entry.binary,
            submodule: entry.submodule,
        });
    }
    OwnedSlice::from_vec(out)
}

pub(crate) fn discover(directory: &Path) -> Result<*mut GitDiscover, Error> {
    let repo = Repository::discover(directory)?;
    let mut arena = ByteArena::new();
    let root = arena.push_str(&repo_root_string(&repo));
    let git_dir = arena.push_str(&canonical_path_string(repo.path()));
    let bare = u8::from(repo.is_bare());
    let arena = arena.freeze();
    let base = arena.as_ptr();
    let owned = Box::new(OwnedDiscover {
        c: GitDiscover {
            root: resolve_span(base, root),
            git_dir: resolve_span(base, git_dir),
            bare,
        },
        _arena: arena,
    });
    Ok(Box::into_raw(owned).cast::<GitDiscover>())
}

pub(crate) fn head(directory: &Path) -> Result<*mut GitHead, Error> {
    let repo = Repository::discover(directory)?;
    let bare = u8::from(repo.is_bare());
    let mut arena = ByteArena::new();
    let root = arena.push_str(&repo_root_string(&repo));
    let git_dir = arena.push_str(&canonical_path_string(repo.path()));

    let (head_kind, head_name_str, head_name_span, head_oid, head_oid_span, head_short, head_subj) =
        match repo.head() {
            Ok(head) => {
                let commit = head
                    .peel(ObjectType::Commit)
                    .ok()
                    .and_then(|o| o.into_commit().ok());
                let oid = commit.as_ref().map(|c| c.id());
                let oid_span = oid.map(|id| arena.push_oid(id)).unwrap_or(Span::EMPTY);
                let short_span = oid
                    .map(|id| push_short_oid(&mut arena, &repo, id))
                    .unwrap_or(Span::EMPTY);
                let subj_span = commit
                    .as_ref()
                    .map(|c| push_commit_summary(&mut arena, c))
                    .unwrap_or(Span::EMPTY);
                if repo.head_detached().unwrap_or(false) {
                    (
                        HEAD_KIND_DETACHED,
                        String::new(),
                        short_span,
                        oid,
                        oid_span,
                        short_span,
                        subj_span,
                    )
                } else {
                    let name = path_bytes_to_string(head.shorthand_bytes());
                    let name_span = arena.push_str(&name);
                    (
                        HEAD_KIND_BRANCH,
                        name,
                        name_span,
                        oid,
                        oid_span,
                        short_span,
                        subj_span,
                    )
                }
            }
            Err(err) if err.code() == ErrorCode::UnbornBranch => {
                let name = repo
                    .find_reference("HEAD")
                    .ok()
                    .and_then(|r| {
                        r.symbolic_target_bytes()
                            .and_then(|b| b.strip_prefix(b"refs/heads/"))
                            .map(path_bytes_to_string)
                    })
                    .unwrap_or_else(|| "HEAD".to_string());
                let name_span = arena.push_str(&name);
                (
                    HEAD_KIND_UNBORN,
                    name,
                    name_span,
                    None,
                    Span::EMPTY,
                    Span::EMPTY,
                    Span::EMPTY,
                )
            }
            Err(err) => return Err(err),
        };

    let mut upstream_name = None;
    let upstream_info = if head_kind == HEAD_KIND_BRANCH {
        repo.find_branch(&head_name_str, BranchType::Local)
            .ok()
            .and_then(|branch: Branch<'_>| branch.upstream().ok())
            .and_then(|up| {
                let name = up
                    .name_bytes()
                    .ok()
                    .map(path_bytes_to_string)
                    .or_else(|| Some(path_bytes_to_string(up.get().shorthand_bytes())))?;
                let up_oid = up.get().peel_to_commit().ok().map(|c| c.id());
                let (ahead, behind) = match (head_oid, up_oid) {
                    (Some(l), Some(u)) => repo.graph_ahead_behind(l, u).unwrap_or((0, 0)),
                    _ => (0, 0),
                };
                let name_span = arena.push_str(&name);
                let oid_span = up_oid.map(|o| arena.push_oid(o)).unwrap_or(Span::EMPTY);
                upstream_name = Some(name);
                Some(RawRefInfo {
                    name: name_span,
                    oid: oid_span,
                    ahead,
                    behind,
                })
            })
    } else {
        None
    };

    let push_info = if head_kind == HEAD_KIND_BRANCH {
        resolve_push_target(
            &repo,
            &mut arena,
            &head_name_str,
            upstream_name.as_deref(),
            head_oid,
        )
    } else {
        None
    };

    let arena = arena.freeze();
    let base = arena.as_ptr();
    let owned = Box::new(OwnedHead {
        c: GitHead {
            root: resolve_span(base, root),
            git_dir: resolve_span(base, git_dir),
            bare,
            head_kind,
            head_name: resolve_span(base, head_name_span),
            head_oid: resolve_span(base, head_oid_span),
            head_short_oid: resolve_span(base, head_short),
            head_subject: resolve_span(base, head_subj),
            upstream: materialize_ref_info(base, upstream_info),
            push: materialize_ref_info(base, push_info),
        },
        _arena: arena,
    });
    Ok(Box::into_raw(owned).cast::<GitHead>())
}

pub(crate) fn changes(directory: &Path) -> Result<*mut GitChanges, Error> {
    let repo = Repository::discover(directory)?;
    let mut untracked = Vec::new();
    let mut unstaged = Vec::new();
    let mut staged = Vec::new();

    if !repo.is_bare() {
        let submodules = collect_submodule_paths(&repo);
        let mut opts = StatusOptions::new();
        opts.include_untracked(true)
            .recurse_untracked_dirs(true)
            .include_ignored(false)
            .renames_head_to_index(true)
            .renames_index_to_workdir(true)
            .renames_from_rewrites(true)
            .include_unmodified(false)
            .update_index(false);

        for entry in repo.statuses(Some(&mut opts))?.iter() {
            let flags = entry.status();
            let raw_path = entry.path_bytes().to_vec();

            if flags.is_conflicted() {
                let delta = entry.index_to_workdir();
                let submodule = delta_is_submodule(delta.as_ref(), &raw_path, &submodules);
                let binary = !submodule && is_binary_workdir_file(&repo, &raw_path);
                unstaged.push(FileEntry {
                    path: raw_path,
                    old_path: None,
                    status: STATUS_CONFLICT,
                    binary,
                    submodule,
                });
                continue;
            }

            let h2i = entry.head_to_index();
            let i2w = entry.index_to_workdir();

            if flags.is_index_new()
                || flags.is_index_modified()
                || flags.is_index_deleted()
                || flags.is_index_renamed()
                || flags.is_index_typechange()
            {
                let (path, old_path, status_code) = if let Some(d) = h2i.as_ref() {
                    let p = d
                        .new_file()
                        .path_bytes()
                        .or_else(|| d.old_file().path_bytes())
                        .unwrap_or(&raw_path)
                        .to_vec();
                    let st = if flags.is_index_renamed() || d.status() == Delta::Renamed {
                        STATUS_RENAMED
                    } else if flags.is_index_new() {
                        STATUS_NEW
                    } else if flags.is_index_deleted() {
                        STATUS_DELETED
                    } else if flags.is_index_typechange() {
                        STATUS_TYPECHANGE
                    } else {
                        STATUS_MODIFIED
                    };
                    let op = if st == STATUS_RENAMED {
                        d.old_file().path_bytes().map(|b| b.to_vec())
                    } else {
                        None
                    };
                    (p, op, st)
                } else {
                    let st = if flags.is_index_new() {
                        STATUS_NEW
                    } else if flags.is_index_deleted() {
                        STATUS_DELETED
                    } else if flags.is_index_renamed() {
                        STATUS_RENAMED
                    } else if flags.is_index_typechange() {
                        STATUS_TYPECHANGE
                    } else {
                        STATUS_MODIFIED
                    };
                    (raw_path.clone(), None, st)
                };
                let submodule = delta_is_submodule(h2i.as_ref(), &path, &submodules);
                let binary = !submodule && is_binary_index_or_head(&repo, h2i.as_ref());
                staged.push(FileEntry {
                    path,
                    old_path,
                    status: status_code,
                    binary,
                    submodule,
                });
            }

            if flags.is_wt_modified()
                || flags.is_wt_deleted()
                || flags.is_wt_renamed()
                || flags.is_wt_typechange()
            {
                let (path, old_path, status_code) = if let Some(d) = i2w.as_ref() {
                    let p = d
                        .new_file()
                        .path_bytes()
                        .or_else(|| d.old_file().path_bytes())
                        .unwrap_or(&raw_path)
                        .to_vec();
                    let st = if flags.is_wt_renamed() || d.status() == Delta::Renamed {
                        STATUS_RENAMED
                    } else if flags.is_wt_deleted() {
                        STATUS_DELETED
                    } else if flags.is_wt_typechange() {
                        STATUS_TYPECHANGE
                    } else {
                        STATUS_MODIFIED
                    };
                    let op = if st == STATUS_RENAMED {
                        d.old_file().path_bytes().map(|b| b.to_vec())
                    } else {
                        None
                    };
                    (p, op, st)
                } else {
                    let st = if flags.is_wt_deleted() {
                        STATUS_DELETED
                    } else if flags.is_wt_renamed() {
                        STATUS_RENAMED
                    } else if flags.is_wt_typechange() {
                        STATUS_TYPECHANGE
                    } else {
                        STATUS_MODIFIED
                    };
                    (raw_path.clone(), None, st)
                };
                let submodule = delta_is_submodule(i2w.as_ref(), &path, &submodules);
                let binary = !submodule
                    && (is_binary_index_or_head(&repo, i2w.as_ref())
                        || is_binary_workdir_file(&repo, &path));
                unstaged.push(FileEntry {
                    path,
                    old_path,
                    status: status_code,
                    binary,
                    submodule,
                });
            }

            if flags.is_wt_new() {
                let submodule = delta_is_submodule(i2w.as_ref(), &raw_path, &submodules);
                untracked.push(FileEntry {
                    path: raw_path,
                    old_path: None,
                    status: STATUS_NEW,
                    binary: false,
                    submodule,
                });
            }
        }

        untracked.sort_by(|a, b| a.path.cmp(&b.path));
        unstaged.sort_by(|a, b| a.path.cmp(&b.path));
        staged.sort_by(|a, b| a.path.cmp(&b.path));
    }

    let mut arena = ByteArena::new();
    let raw_untracked = pack_file_entries(untracked, &mut arena);
    let raw_unstaged = pack_file_entries(unstaged, &mut arena);
    let raw_staged = pack_file_entries(staged, &mut arena);
    let arena = arena.freeze();
    let base = arena.as_ptr();

    let owned_untracked = materialize_file_entries(base, raw_untracked);
    let owned_unstaged = materialize_file_entries(base, raw_unstaged);
    let owned_staged = materialize_file_entries(base, raw_staged);

    let owned = Box::new(OwnedChanges {
        c: GitChanges {
            untracked: owned_untracked.as_ptr(),
            untracked_len: owned_untracked.len,
            unstaged: owned_unstaged.as_ptr(),
            unstaged_len: owned_unstaged.len,
            staged: owned_staged.as_ptr(),
            staged_len: owned_staged.len,
        },
        _arena: arena,
        _untracked: owned_untracked,
        _unstaged: owned_unstaged,
        _staged: owned_staged,
    });
    Ok(Box::into_raw(owned).cast::<GitChanges>())
}

struct RawStashEntry {
    index: usize,
    oid: Span,
    short_oid: Span,
    message: Span,
}

pub(crate) fn stashes(directory: &Path) -> Result<*mut GitStashes, Error> {
    let mut repo = Repository::discover(directory)?;
    let mut raw_list = Vec::new();
    let _ = repo.stash_foreach(|index, message, oid| {
        raw_list.push((index, message.to_string(), *oid));
        true
    });

    let mut arena = ByteArena::new();
    let mut raw_entries = Vec::with_capacity(raw_list.len());
    for (index, message, oid) in raw_list {
        raw_entries.push(RawStashEntry {
            index,
            oid: arena.push_oid(oid),
            short_oid: push_short_oid(&mut arena, &repo, oid),
            message: arena.push_str(&message),
        });
    }

    let arena = arena.freeze();
    let base = arena.as_ptr();
    let mut entries = Vec::with_capacity(raw_entries.len());
    for entry in raw_entries {
        entries.push(GitStashEntry {
            index: entry.index,
            oid: resolve_span(base, entry.oid),
            short_oid: resolve_span(base, entry.short_oid),
            message: resolve_span(base, entry.message),
        });
    }
    let owned_entries = OwnedSlice::from_vec(entries);

    let owned = Box::new(OwnedStashes {
        c: GitStashes {
            entries: owned_entries.as_ptr(),
            len: owned_entries.len,
        },
        _arena: arena,
        _entries: owned_entries,
    });
    Ok(Box::into_raw(owned).cast::<GitStashes>())
}

struct RawCommitEntry {
    oid: Span,
    short_oid: Span,
    subject: Span,
}

pub(crate) fn revwalk(
    directory: &Path,
    include_ref: Option<&str>,
    exclude_ref: Option<&str>,
    limit: usize,
) -> Result<*mut GitRevwalk, Error> {
    let repo = Repository::discover(directory)?;
    let max_items = if limit == 0 {
        DEFAULT_MAX_REVWALK
    } else {
        limit
    };
    let inc_spec = include_ref.filter(|s| !s.is_empty()).unwrap_or("HEAD");
    let inc_oid = repo.revparse_single(inc_spec)?.peel_to_commit()?.id();
    let exc_oid = match exclude_ref.filter(|s| !s.is_empty()) {
        Some(spec) => Some(repo.revparse_single(spec)?.peel_to_commit()?.id()),
        None => None,
    };

    let mut walk = repo.revwalk()?;
    walk.set_sorting(Sort::TOPOLOGICAL | Sort::TIME)?;
    walk.push(inc_oid)?;
    if let Some(hide_oid) = exc_oid {
        walk.hide(hide_oid)?;
    }

    let mut arena = ByteArena::new();
    let mut raw_entries = Vec::new();
    for item in walk.take(max_items) {
        let Ok(oid) = item else {
            break;
        };
        let oid_span = arena.push_oid(oid);
        let short_span = push_short_oid(&mut arena, &repo, oid);
        let subj_span = repo
            .find_commit(oid)
            .map(|c| push_commit_summary(&mut arena, &c))
            .unwrap_or(Span::EMPTY);
        raw_entries.push(RawCommitEntry {
            oid: oid_span,
            short_oid: short_span,
            subject: subj_span,
        });
    }

    let arena = arena.freeze();
    let base = arena.as_ptr();
    let mut entries = Vec::with_capacity(raw_entries.len());
    for entry in raw_entries {
        entries.push(GitCommitEntry {
            oid: resolve_span(base, entry.oid),
            short_oid: resolve_span(base, entry.short_oid),
            subject: resolve_span(base, entry.subject),
        });
    }
    let owned_entries = OwnedSlice::from_vec(entries);

    let owned = Box::new(OwnedRevwalk {
        c: GitRevwalk {
            entries: owned_entries.as_ptr(),
            len: owned_entries.len,
        },
        _arena: arena,
        _entries: owned_entries,
    });
    Ok(Box::into_raw(owned).cast::<GitRevwalk>())
}

struct RawDiffLine {
    content: Span,
    old_lineno: u32,
    new_lineno: u32,
    origin: u8,
    has_old_lineno: u8,
    has_new_lineno: u8,
}

struct RawDiffHunk {
    header: Span,
    old_start: u32,
    old_lines: u32,
    new_start: u32,
    new_lines: u32,
    lines_offset: usize,
    lines_len: usize,
}

pub(crate) fn diff_file(
    directory: &Path,
    file_path: &[u8],
    old_path: Option<&[u8]>,
    staged: bool,
    max_bytes: usize,
) -> Result<*mut GitDiffFile, Error> {
    let repo = Repository::discover(directory)?;
    let byte_limit = if max_bytes == 0 {
        DEFAULT_MAX_DIFF_BYTES
    } else {
        max_bytes
    };

    let mut opts = DiffOptions::new();
    opts.disable_pathspec_match(true)
        .include_typechange(true)
        .include_typechange_trees(true)
        .ignore_submodules(false)
        .context_lines(3);
    opts.pathspec(bytes_to_path(file_path));
    if let Some(op) = old_path
        && !op.is_empty()
    {
        opts.pathspec(bytes_to_path(op));
    }

    let mut diff = if staged {
        let head_tree = repo.head().ok().and_then(|h| h.peel_to_tree().ok());
        repo.diff_tree_to_index(head_tree.as_ref(), None, Some(&mut opts))?
    } else {
        repo.diff_index_to_workdir(None, Some(&mut opts))?
    };

    let mut find_opts = DiffFindOptions::new();
    find_opts.renames(true).renames_from_rewrites(true);
    let _ = diff.find_similar(Some(&mut find_opts));

    let submodules = collect_submodule_paths(&repo);

    let mut target_idx = None;
    for (idx, delta) in diff.deltas().enumerate() {
        let np = delta.new_file().path_bytes();
        let op = delta.old_file().path_bytes();
        if np == Some(file_path) || op == Some(file_path) {
            target_idx = Some(idx);
            break;
        }
    }
    if target_idx.is_none() && diff.deltas().len() > 0 {
        target_idx = Some(0);
    }

    let mut arena = ByteArena::new();

    let Some(idx) = target_idx else {
        let path_span = arena.push_bytes(file_path);
        let old_path_span = arena.push_opt_bytes(old_path.filter(|p| !p.is_empty()));
        let submodule = u8::from(submodules.contains(file_path));
        let arena = arena.freeze();
        let base = arena.as_ptr();
        let owned = Box::new(OwnedDiffFile {
            c: GitDiffFile {
                path: resolve_span(base, path_span),
                old_path: resolve_span(base, old_path_span),
                status: STATUS_MODIFIED,
                binary: 0,
                submodule,
                truncated: 0,
                total_lines: 0,
                hunks: std::ptr::null(),
                hunks_len: 0,
                lines: std::ptr::null(),
                lines_len: 0,
            },
            _arena: arena,
            _hunks: OwnedSlice::from_vec(Vec::new()),
            _lines: OwnedSlice::from_vec(Vec::new()),
        });
        return Ok(Box::into_raw(owned).cast::<GitDiffFile>());
    };

    let delta = diff
        .get_delta(idx)
        .ok_or_else(|| Error::from_str("missing diff delta"))?;
    let res_path = delta
        .new_file()
        .path_bytes()
        .or_else(|| delta.old_file().path_bytes())
        .unwrap_or(file_path);
    let res_old_path = if delta.status() == Delta::Renamed {
        delta.old_file().path_bytes()
    } else {
        old_path.filter(|p| !p.is_empty())
    };
    let status_code = delta_status_code(delta.status());
    let submodule = delta_is_submodule(Some(&delta), res_path, &submodules);
    let binary = !submodule
        && (delta.flags().is_binary()
            || is_binary_index_or_head(&repo, Some(&delta))
            || (!staged && is_binary_workdir_file(&repo, res_path)));

    let path_span = arena.push_bytes(res_path);
    let old_path_span = arena.push_opt_bytes(res_old_path);

    let mut truncated = false;
    let mut total_lines = 0usize;
    let mut accumulated_bytes = 0usize;
    let mut raw_hunks = Vec::new();
    let mut raw_lines = Vec::new();

    if !binary
        && !submodule
        && let Ok(Some(patch)) = Patch::from_diff(&diff, idx)
    {
        let num_hunks = patch.num_hunks();
        'outer: for h_idx in 0..num_hunks {
            let Ok((hunk, num_lines)) = patch.hunk(h_idx) else {
                continue;
            };
            let mut header = hunk.header();
            while header.last() == Some(&b'\n') || header.last() == Some(&b'\r') {
                header = &header[..header.len() - 1];
            }
            if accumulated_bytes + header.len() > byte_limit && total_lines > 0 {
                truncated = true;
                break;
            }
            accumulated_bytes += header.len();

            let header_span = arena.push_bytes(header);
            let lines_offset = raw_lines.len();
            let mut hit_limit = false;

            for l_idx in 0..num_lines {
                let Ok(line) = patch.line_in_hunk(h_idx, l_idx) else {
                    continue;
                };
                let mut content = line.content();
                while content.last() == Some(&b'\n') || content.last() == Some(&b'\r') {
                    content = &content[..content.len() - 1];
                }
                total_lines += 1;
                if accumulated_bytes + content.len() > byte_limit {
                    truncated = true;
                    hit_limit = true;
                    break;
                }
                accumulated_bytes += content.len() + 1;
                let ch = line.origin();
                let origin = if ch.is_ascii() { ch as u8 } else { b' ' };
                let (old_lineno, has_old_lineno) = match line.old_lineno() {
                    Some(n) => (n, 1),
                    None => (0, 0),
                };
                let (new_lineno, has_new_lineno) = match line.new_lineno() {
                    Some(n) => (n, 1),
                    None => (0, 0),
                };
                raw_lines.push(RawDiffLine {
                    content: arena.push_bytes(content),
                    old_lineno,
                    new_lineno,
                    origin,
                    has_old_lineno,
                    has_new_lineno,
                });
            }

            raw_hunks.push(RawDiffHunk {
                header: header_span,
                old_start: hunk.old_start(),
                old_lines: hunk.old_lines(),
                new_start: hunk.new_start(),
                new_lines: hunk.new_lines(),
                lines_offset,
                lines_len: raw_lines.len() - lines_offset,
            });
            if hit_limit {
                break 'outer;
            }
        }
    }

    let arena = arena.freeze();
    let base = arena.as_ptr();

    let mut hunks = Vec::with_capacity(raw_hunks.len());
    for h in raw_hunks {
        hunks.push(GitDiffHunk {
            header: resolve_span(base, h.header),
            old_start: h.old_start,
            old_lines: h.old_lines,
            new_start: h.new_start,
            new_lines: h.new_lines,
            lines_offset: h.lines_offset,
            lines_len: h.lines_len,
        });
    }
    let owned_hunks = OwnedSlice::from_vec(hunks);

    let mut lines = Vec::with_capacity(raw_lines.len());
    for l in raw_lines {
        lines.push(GitDiffLine {
            content: resolve_span(base, l.content),
            old_lineno: l.old_lineno,
            new_lineno: l.new_lineno,
            origin: l.origin,
            has_old_lineno: l.has_old_lineno,
            has_new_lineno: l.has_new_lineno,
        });
    }
    let owned_lines = OwnedSlice::from_vec(lines);

    let owned = Box::new(OwnedDiffFile {
        c: GitDiffFile {
            path: resolve_span(base, path_span),
            old_path: resolve_span(base, old_path_span),
            status: status_code,
            binary: u8::from(binary),
            submodule: u8::from(submodule),
            truncated: u8::from(truncated),
            total_lines,
            hunks: owned_hunks.as_ptr(),
            hunks_len: owned_hunks.len,
            lines: owned_lines.as_ptr(),
            lines_len: owned_lines.len,
        },
        _arena: arena,
        _hunks: owned_hunks,
        _lines: owned_lines,
    });
    Ok(Box::into_raw(owned).cast::<GitDiffFile>())
}

/// # Safety
/// `ptr` must be null or a pointer returned by `discover()` that has not yet been freed.
pub(crate) unsafe fn free_discover(ptr: *mut GitDiscover) {
    if !ptr.is_null() {
        unsafe { drop(Box::from_raw(ptr.cast::<OwnedDiscover>())) };
    }
}

/// # Safety
/// `ptr` must be null or a pointer returned by `head()` that has not yet been freed.
pub(crate) unsafe fn free_head(ptr: *mut GitHead) {
    if !ptr.is_null() {
        unsafe { drop(Box::from_raw(ptr.cast::<OwnedHead>())) };
    }
}

/// # Safety
/// `ptr` must be null or a pointer returned by `changes()` that has not yet been freed.
pub(crate) unsafe fn free_changes(ptr: *mut GitChanges) {
    if !ptr.is_null() {
        unsafe { drop(Box::from_raw(ptr.cast::<OwnedChanges>())) };
    }
}

/// # Safety
/// `ptr` must be null or a pointer returned by `stashes()` that has not yet been freed.
pub(crate) unsafe fn free_stashes(ptr: *mut GitStashes) {
    if !ptr.is_null() {
        unsafe { drop(Box::from_raw(ptr.cast::<OwnedStashes>())) };
    }
}

/// # Safety
/// `ptr` must be null or a pointer returned by `revwalk()` that has not yet been freed.
pub(crate) unsafe fn free_revwalk(ptr: *mut GitRevwalk) {
    if !ptr.is_null() {
        unsafe { drop(Box::from_raw(ptr.cast::<OwnedRevwalk>())) };
    }
}

/// # Safety
/// `ptr` must be null or a pointer returned by `diff_file()` that has not yet been freed.
pub(crate) unsafe fn free_diff_file(ptr: *mut GitDiffFile) {
    if !ptr.is_null() {
        unsafe { drop(Box::from_raw(ptr.cast::<OwnedDiffFile>())) };
    }
}
