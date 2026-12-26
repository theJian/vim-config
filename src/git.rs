//! Repository discovery, branch/status summaries, and generic structured Git
//! queries (head, working-tree changes, stashes, revwalk, and single-file diff).
//! Lookups run synchronously; Lua wrappers execute them in libuv workers.
//! Structured queries encode MessagePack bytes into a `Vec<u8>`, which `src/lib.rs`
//! wraps in a single `FfiBuf` returned by pointer and decoded by Neovim's C
//! `vim.mpack.decode`. Optional map keys are omitted when absent so Lua receives
//! plain `nil` instead of `vim.NIL`.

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
const HEX_DIGITS: &[u8; 16] = b"0123456789abcdef";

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

struct MpackWriter {
    buf: Vec<u8>,
}

impl MpackWriter {
    fn new() -> Self {
        Self { buf: Vec::new() }
    }

    fn into_bytes(self) -> Vec<u8> {
        self.buf
    }

    fn write_bool(&mut self, v: bool) {
        self.buf.push(if v { 0xc3 } else { 0xc2 });
    }

    fn write_u64(&mut self, v: u64) {
        if v <= 0x7f {
            self.buf.push(v as u8);
        } else if v <= u64::from(u8::MAX) {
            self.buf.push(0xcc);
            self.buf.push(v as u8);
        } else if v <= u64::from(u16::MAX) {
            self.buf.push(0xcd);
            self.buf.extend_from_slice(&(v as u16).to_be_bytes());
        } else if v <= u64::from(u32::MAX) {
            self.buf.push(0xce);
            self.buf.extend_from_slice(&(v as u32).to_be_bytes());
        } else {
            self.buf.push(0xcf);
            self.buf.extend_from_slice(&v.to_be_bytes());
        }
    }

    fn write_usize(&mut self, v: usize) {
        self.write_u64(v as u64);
    }

    fn write_u32(&mut self, v: u32) {
        self.write_u64(u64::from(v));
    }

    fn write_bytes(&mut self, bytes: &[u8]) {
        let len = bytes.len();
        if len <= 31 {
            self.buf.push(0xa0 | (len as u8));
        } else if len <= usize::from(u8::MAX) {
            self.buf.push(0xd9);
            self.buf.push(len as u8);
        } else if len <= usize::from(u16::MAX) {
            self.buf.push(0xda);
            self.buf.extend_from_slice(&(len as u16).to_be_bytes());
        } else {
            self.buf.push(0xdb);
            self.buf.extend_from_slice(&(len as u32).to_be_bytes());
        }
        self.buf.extend_from_slice(bytes);
    }

    fn write_str(&mut self, s: &str) {
        self.write_bytes(s.as_bytes());
    }

    fn write_oid(&mut self, oid: Oid) {
        let mut hex = [0u8; 40];
        for (i, &byte) in oid.as_bytes().iter().enumerate() {
            hex[i * 2] = HEX_DIGITS[(byte >> 4) as usize];
            hex[i * 2 + 1] = HEX_DIGITS[(byte & 0x0f) as usize];
        }
        self.write_bytes(&hex);
    }

    fn write_array_len(&mut self, len: usize) {
        if len <= 15 {
            self.buf.push(0x90 | (len as u8));
        } else if len <= usize::from(u16::MAX) {
            self.buf.push(0xdc);
            self.buf.extend_from_slice(&(len as u16).to_be_bytes());
        } else {
            self.buf.push(0xdd);
            self.buf.extend_from_slice(&(len as u32).to_be_bytes());
        }
    }

    fn write_map_len(&mut self, len: usize) {
        if len <= 15 {
            self.buf.push(0x80 | (len as u8));
        } else if len <= usize::from(u16::MAX) {
            self.buf.push(0xde);
            self.buf.extend_from_slice(&(len as u16).to_be_bytes());
        } else {
            self.buf.push(0xdf);
            self.buf.extend_from_slice(&(len as u32).to_be_bytes());
        }
    }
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

fn short_oid(repo: &Repository, oid: Oid) -> Vec<u8> {
    if let Ok(obj) = repo.find_object(oid, None)
        && let Ok(short) = obj.short_id()
    {
        return short.to_vec();
    }
    let full = oid.to_string();
    full.as_bytes()[..full.len().min(7)].to_vec()
}

fn commit_summary_bytes(commit: &Commit<'_>) -> Vec<u8> {
    commit
        .summary_bytes()
        .map(|b| b.to_vec())
        .unwrap_or_default()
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

fn delta_status_name(status: Delta) -> &'static str {
    match status {
        Delta::Added | Delta::Untracked => "new",
        Delta::Deleted => "deleted",
        Delta::Modified => "modified",
        Delta::Renamed => "renamed",
        Delta::Copied => "copied",
        Delta::Typechange => "typechange",
        Delta::Conflicted => "conflict",
        _ => "modified",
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
    status: &'static str,
    binary: bool,
    submodule: bool,
}

struct RefInfo {
    name: String,
    oid: Option<Oid>,
    ahead: usize,
    behind: usize,
}

fn resolve_push_target(
    repo: &Repository,
    branch_name: &str,
    upstream_name: Option<&str>,
    local_oid: Option<Oid>,
) -> Option<RefInfo> {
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
    Some(RefInfo {
        name: push_name,
        oid: target_oid,
        ahead,
        behind,
    })
}

fn write_ref_info(mw: &mut MpackWriter, info: &RefInfo) {
    mw.write_map_len(4);
    mw.write_str("name");
    mw.write_str(&info.name);
    mw.write_str("oid");
    match info.oid {
        Some(oid) => mw.write_oid(oid),
        None => mw.write_str(""),
    }
    mw.write_str("ahead");
    mw.write_usize(info.ahead);
    mw.write_str("behind");
    mw.write_usize(info.behind);
}

fn write_file_entries(mw: &mut MpackWriter, entries: &[FileEntry]) {
    mw.write_array_len(entries.len());
    for entry in entries {
        mw.write_map_len(4 + usize::from(entry.old_path.is_some()));
        mw.write_str("path");
        mw.write_bytes(&entry.path);
        if let Some(old_path) = entry.old_path.as_deref() {
            mw.write_str("old_path");
            mw.write_bytes(old_path);
        }
        mw.write_str("status");
        mw.write_str(entry.status);
        mw.write_str("binary");
        mw.write_bool(entry.binary);
        mw.write_str("submodule");
        mw.write_bool(entry.submodule);
    }
}

pub(crate) fn discover(directory: &Path) -> Result<Vec<u8>, Error> {
    let repo = Repository::discover(directory)?;
    let mut mw = MpackWriter::new();
    mw.write_map_len(3);
    mw.write_str("root");
    mw.write_str(&repo_root_string(&repo));
    mw.write_str("git_dir");
    mw.write_str(&canonical_path_string(repo.path()));
    mw.write_str("bare");
    mw.write_bool(repo.is_bare());
    Ok(mw.into_bytes())
}

pub(crate) fn head(directory: &Path) -> Result<Vec<u8>, Error> {
    let repo = Repository::discover(directory)?;
    let bare = repo.is_bare();
    let root = repo_root_string(&repo);
    let git_dir = canonical_path_string(repo.path());

    let (head_kind, head_name, head_oid, head_short_oid, head_subject) = match repo.head() {
        Ok(head) => {
            let commit = head
                .peel(ObjectType::Commit)
                .ok()
                .and_then(|o| o.into_commit().ok());
            let oid = commit.as_ref().map(|c| c.id());
            let short = oid.map(|id| short_oid(&repo, id)).unwrap_or_default();
            let subject = commit
                .as_ref()
                .map(commit_summary_bytes)
                .unwrap_or_default();
            if repo.head_detached().unwrap_or(false) {
                (
                    "detached",
                    path_bytes_to_string(&short),
                    oid,
                    short,
                    subject,
                )
            } else {
                let name = path_bytes_to_string(head.shorthand_bytes());
                ("branch", name, oid, short, subject)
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
            ("unborn", name, None, Vec::new(), Vec::new())
        }
        Err(err) => return Err(err),
    };

    let upstream_info = if head_kind == "branch" {
        repo.find_branch(&head_name, BranchType::Local)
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
                Some(RefInfo {
                    name,
                    oid: up_oid,
                    ahead,
                    behind,
                })
            })
    } else {
        None
    };

    let push_info = if head_kind == "branch" {
        resolve_push_target(
            &repo,
            &head_name,
            upstream_info.as_ref().map(|u| u.name.as_str()),
            head_oid,
        )
    } else {
        None
    };

    let mut mw = MpackWriter::new();
    mw.write_map_len(4 + usize::from(upstream_info.is_some()) + usize::from(push_info.is_some()));
    mw.write_str("root");
    mw.write_str(&root);
    mw.write_str("git_dir");
    mw.write_str(&git_dir);
    mw.write_str("bare");
    mw.write_bool(bare);

    mw.write_str("head");
    mw.write_map_len(5);
    mw.write_str("kind");
    mw.write_str(head_kind);
    mw.write_str("name");
    mw.write_str(&head_name);
    mw.write_str("oid");
    match head_oid {
        Some(oid) => mw.write_oid(oid),
        None => mw.write_str(""),
    }
    mw.write_str("short_oid");
    mw.write_bytes(&head_short_oid);
    mw.write_str("subject");
    mw.write_bytes(&head_subject);

    if let Some(up) = upstream_info.as_ref() {
        mw.write_str("upstream");
        write_ref_info(&mut mw, up);
    }
    if let Some(push) = push_info.as_ref() {
        mw.write_str("push");
        write_ref_info(&mut mw, push);
    }
    Ok(mw.into_bytes())
}

pub(crate) fn changes(directory: &Path) -> Result<Vec<u8>, Error> {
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
                    status: "conflict",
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
                let (path, old_path, status_str) = if let Some(d) = h2i.as_ref() {
                    let p = d
                        .new_file()
                        .path_bytes()
                        .or_else(|| d.old_file().path_bytes())
                        .unwrap_or(&raw_path)
                        .to_vec();
                    let st = if flags.is_index_renamed() || d.status() == Delta::Renamed {
                        "renamed"
                    } else if flags.is_index_new() {
                        "new"
                    } else if flags.is_index_deleted() {
                        "deleted"
                    } else if flags.is_index_typechange() {
                        "typechange"
                    } else {
                        "modified"
                    };
                    let op = if st == "renamed" {
                        d.old_file().path_bytes().map(|b| b.to_vec())
                    } else {
                        None
                    };
                    (p, op, st)
                } else {
                    let st = if flags.is_index_new() {
                        "new"
                    } else if flags.is_index_deleted() {
                        "deleted"
                    } else if flags.is_index_renamed() {
                        "renamed"
                    } else if flags.is_index_typechange() {
                        "typechange"
                    } else {
                        "modified"
                    };
                    (raw_path.clone(), None, st)
                };
                let submodule = delta_is_submodule(h2i.as_ref(), &path, &submodules);
                let binary = !submodule && is_binary_index_or_head(&repo, h2i.as_ref());
                staged.push(FileEntry {
                    path,
                    old_path,
                    status: status_str,
                    binary,
                    submodule,
                });
            }

            if flags.is_wt_modified()
                || flags.is_wt_deleted()
                || flags.is_wt_renamed()
                || flags.is_wt_typechange()
            {
                let (path, old_path, status_str) = if let Some(d) = i2w.as_ref() {
                    let p = d
                        .new_file()
                        .path_bytes()
                        .or_else(|| d.old_file().path_bytes())
                        .unwrap_or(&raw_path)
                        .to_vec();
                    let st = if flags.is_wt_renamed() || d.status() == Delta::Renamed {
                        "renamed"
                    } else if flags.is_wt_deleted() {
                        "deleted"
                    } else if flags.is_wt_typechange() {
                        "typechange"
                    } else {
                        "modified"
                    };
                    let op = if st == "renamed" {
                        d.old_file().path_bytes().map(|b| b.to_vec())
                    } else {
                        None
                    };
                    (p, op, st)
                } else {
                    let st = if flags.is_wt_deleted() {
                        "deleted"
                    } else if flags.is_wt_renamed() {
                        "renamed"
                    } else if flags.is_wt_typechange() {
                        "typechange"
                    } else {
                        "modified"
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
                    status: status_str,
                    binary,
                    submodule,
                });
            }

            if flags.is_wt_new() {
                let submodule = delta_is_submodule(i2w.as_ref(), &raw_path, &submodules);
                untracked.push(FileEntry {
                    path: raw_path,
                    old_path: None,
                    status: "new",
                    binary: false,
                    submodule,
                });
            }
        }

        untracked.sort_by(|a, b| a.path.cmp(&b.path));
        unstaged.sort_by(|a, b| a.path.cmp(&b.path));
        staged.sort_by(|a, b| a.path.cmp(&b.path));
    }

    let mut mw = MpackWriter::new();
    mw.write_map_len(3);
    mw.write_str("untracked");
    write_file_entries(&mut mw, &untracked);
    mw.write_str("unstaged");
    write_file_entries(&mut mw, &unstaged);
    mw.write_str("staged");
    write_file_entries(&mut mw, &staged);
    Ok(mw.into_bytes())
}

pub(crate) fn stashes(directory: &Path) -> Result<Vec<u8>, Error> {
    let mut repo = Repository::discover(directory)?;
    let mut raw = Vec::new();
    let _ = repo.stash_foreach(|index, message, oid| {
        raw.push((index, message.to_string(), *oid));
        true
    });

    let mut mw = MpackWriter::new();
    mw.write_array_len(raw.len());
    for (index, message, oid) in raw {
        mw.write_map_len(4);
        mw.write_str("index");
        mw.write_usize(index);
        mw.write_str("oid");
        mw.write_oid(oid);
        mw.write_str("short_oid");
        mw.write_bytes(&short_oid(&repo, oid));
        mw.write_str("message");
        mw.write_str(&message);
    }
    Ok(mw.into_bytes())
}

pub(crate) fn revwalk(
    directory: &Path,
    include_ref: Option<&str>,
    exclude_ref: Option<&str>,
    limit: usize,
) -> Result<Vec<u8>, Error> {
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

    let mut commits = Vec::new();
    for item in walk.take(max_items) {
        let Ok(oid) = item else {
            break;
        };
        let short = short_oid(&repo, oid);
        let subject = repo
            .find_commit(oid)
            .map(|c| commit_summary_bytes(&c))
            .unwrap_or_default();
        commits.push((oid, short, subject));
    }

    let mut mw = MpackWriter::new();
    mw.write_array_len(commits.len());
    for (oid, short, subject) in commits {
        mw.write_map_len(3);
        mw.write_str("oid");
        mw.write_oid(oid);
        mw.write_str("short_oid");
        mw.write_bytes(&short);
        mw.write_str("subject");
        mw.write_bytes(&subject);
    }
    Ok(mw.into_bytes())
}

struct DiffLineItem {
    origin: char,
    old_lineno: Option<u32>,
    new_lineno: Option<u32>,
    content: Vec<u8>,
}

struct DiffHunkItem {
    header: Vec<u8>,
    old_start: u32,
    old_lines: u32,
    new_start: u32,
    new_lines: u32,
    lines: Vec<DiffLineItem>,
}

pub(crate) fn diff_file(
    directory: &Path,
    file_path: &[u8],
    old_path: Option<&[u8]>,
    staged: bool,
    max_bytes: usize,
) -> Result<Vec<u8>, Error> {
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

    let Some(idx) = target_idx else {
        let opt_old = old_path.filter(|p| !p.is_empty());
        let mut mw = MpackWriter::new();
        mw.write_map_len(7 + usize::from(opt_old.is_some()));
        mw.write_str("path");
        mw.write_bytes(file_path);
        if let Some(op) = opt_old {
            mw.write_str("old_path");
            mw.write_bytes(op);
        }
        mw.write_str("status");
        mw.write_str("modified");
        mw.write_str("binary");
        mw.write_bool(false);
        mw.write_str("submodule");
        mw.write_bool(submodules.contains(file_path));
        mw.write_str("truncated");
        mw.write_bool(false);
        mw.write_str("total_lines");
        mw.write_usize(0);
        mw.write_str("hunks");
        mw.write_array_len(0);
        return Ok(mw.into_bytes());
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
    let status_str = delta_status_name(delta.status());
    let submodule = delta_is_submodule(Some(&delta), res_path, &submodules);
    let binary = !submodule
        && (delta.flags().is_binary()
            || is_binary_index_or_head(&repo, Some(&delta))
            || (!staged && is_binary_workdir_file(&repo, res_path)));

    let mut truncated = false;
    let mut total_lines = 0usize;
    let mut accumulated_bytes = 0usize;
    let mut hunks = Vec::new();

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

            let mut lines = Vec::new();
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
                lines.push(DiffLineItem {
                    origin: line.origin(),
                    old_lineno: line.old_lineno(),
                    new_lineno: line.new_lineno(),
                    content: content.to_vec(),
                });
            }

            hunks.push(DiffHunkItem {
                header: header.to_vec(),
                old_start: hunk.old_start(),
                old_lines: hunk.old_lines(),
                new_start: hunk.new_start(),
                new_lines: hunk.new_lines(),
                lines,
            });
            if hit_limit {
                break 'outer;
            }
        }
    }

    let mut mw = MpackWriter::new();
    mw.write_map_len(7 + usize::from(res_old_path.is_some()));
    mw.write_str("path");
    mw.write_bytes(res_path);
    if let Some(op) = res_old_path {
        mw.write_str("old_path");
        mw.write_bytes(op);
    }
    mw.write_str("status");
    mw.write_str(status_str);
    mw.write_str("binary");
    mw.write_bool(binary);
    mw.write_str("submodule");
    mw.write_bool(submodule);
    mw.write_str("truncated");
    mw.write_bool(truncated);
    mw.write_str("total_lines");
    mw.write_usize(total_lines);
    mw.write_str("hunks");
    mw.write_array_len(hunks.len());

    let mut obuf = [0u8; 4];
    for hunk in hunks {
        mw.write_map_len(6);
        mw.write_str("header");
        mw.write_bytes(&hunk.header);
        mw.write_str("old_start");
        mw.write_u32(hunk.old_start);
        mw.write_str("old_lines");
        mw.write_u32(hunk.old_lines);
        mw.write_str("new_start");
        mw.write_u32(hunk.new_start);
        mw.write_str("new_lines");
        mw.write_u32(hunk.new_lines);
        mw.write_str("lines");
        mw.write_array_len(hunk.lines.len());
        for line in hunk.lines {
            mw.write_map_len(
                2 + usize::from(line.old_lineno.is_some()) + usize::from(line.new_lineno.is_some()),
            );
            mw.write_str("origin");
            mw.write_str(line.origin.encode_utf8(&mut obuf));
            if let Some(n) = line.old_lineno {
                mw.write_str("old_lineno");
                mw.write_u32(n);
            }
            if let Some(n) = line.new_lineno {
                mw.write_str("new_lineno");
                mw.write_u32(n);
            }
            mw.write_str("content");
            mw.write_bytes(&line.content);
        }
    }

    Ok(mw.into_bytes())
}
