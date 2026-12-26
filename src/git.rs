//! Repository discovery, branch/status summaries, and generic structured Git
//! queries (head, working-tree changes, stashes, revwalk, and single-file diff).
//! Lookups run synchronously; Lua wrappers execute them in libuv workers.
//! Structured queries serialize `#[derive(Serialize)]` structs as MessagePack
//! bytes via `rmp_serde::to_vec_named` (omitting `None` fields so Lua receives
//! plain `nil` instead of `vim.NIL` and using `serde_bytes` for raw byte fields).

use git2::{
    Branch, BranchType, Commit, Delta, DiffFindOptions, DiffOptions, Error, ErrorCode, FileMode,
    ObjectType, Oid, Patch, Repository, Sort, Status, StatusOptions,
};
use serde::Serialize;
use std::collections::HashSet;
use std::fs::File;
use std::io::Read;
use std::path::Path;

const DEFAULT_MAX_REVWALK: usize = 500;
const DEFAULT_MAX_DIFF_BYTES: usize = 256 * 1024;
const BINARY_SNIFF_BYTES: usize = 8000;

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

fn encode<T: Serialize>(value: &T) -> Result<Vec<u8>, Error> {
    rmp_serde::to_vec_named(value).map_err(|err| Error::from_str(&err.to_string()))
}

#[derive(Serialize)]
struct DiscoverInfo {
    root: String,
    git_dir: String,
    bare: bool,
}

#[derive(Serialize)]
struct RefInfo {
    name: String,
    oid: String,
    ahead: usize,
    behind: usize,
}

#[derive(Serialize)]
struct HeadDetail {
    kind: &'static str,
    name: String,
    oid: String,
    #[serde(with = "serde_bytes")]
    short_oid: Vec<u8>,
    #[serde(with = "serde_bytes")]
    subject: Vec<u8>,
}

#[derive(Serialize)]
struct HeadInfo {
    root: String,
    git_dir: String,
    bare: bool,
    head: HeadDetail,
    #[serde(skip_serializing_if = "Option::is_none")]
    upstream: Option<RefInfo>,
    #[serde(skip_serializing_if = "Option::is_none")]
    push: Option<RefInfo>,
}

#[derive(Serialize)]
struct FileEntry {
    #[serde(with = "serde_bytes")]
    path: Vec<u8>,
    #[serde(skip_serializing_if = "Option::is_none", with = "serde_bytes")]
    old_path: Option<Vec<u8>>,
    status: &'static str,
    binary: bool,
    submodule: bool,
}

#[derive(Serialize)]
struct ChangesInfo {
    untracked: Vec<FileEntry>,
    unstaged: Vec<FileEntry>,
    staged: Vec<FileEntry>,
}

#[derive(Serialize)]
struct StashEntry {
    index: usize,
    oid: String,
    #[serde(with = "serde_bytes")]
    short_oid: Vec<u8>,
    message: String,
}

#[derive(Serialize)]
struct CommitEntry {
    oid: String,
    #[serde(with = "serde_bytes")]
    short_oid: Vec<u8>,
    #[serde(with = "serde_bytes")]
    subject: Vec<u8>,
}

#[derive(Serialize)]
struct DiffLineItem {
    origin: char,
    #[serde(skip_serializing_if = "Option::is_none")]
    old_lineno: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    new_lineno: Option<u32>,
    #[serde(with = "serde_bytes")]
    content: Vec<u8>,
}

#[derive(Serialize)]
struct DiffHunkItem {
    #[serde(with = "serde_bytes")]
    header: Vec<u8>,
    old_start: u32,
    old_lines: u32,
    new_start: u32,
    new_lines: u32,
    lines: Vec<DiffLineItem>,
}

#[derive(Serialize)]
struct DiffFileInfo {
    #[serde(with = "serde_bytes")]
    path: Vec<u8>,
    #[serde(skip_serializing_if = "Option::is_none", with = "serde_bytes")]
    old_path: Option<Vec<u8>>,
    status: &'static str,
    binary: bool,
    submodule: bool,
    truncated: bool,
    total_lines: usize,
    hunks: Vec<DiffHunkItem>,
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
        oid: target_oid.map(|o| o.to_string()).unwrap_or_default(),
        ahead,
        behind,
    })
}

pub(crate) fn discover(directory: &Path) -> Result<Vec<u8>, Error> {
    let repo = Repository::discover(directory)?;
    encode(&DiscoverInfo {
        root: repo_root_string(&repo),
        git_dir: canonical_path_string(repo.path()),
        bare: repo.is_bare(),
    })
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

    let upstream = if head_kind == "branch" {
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
                    oid: up_oid.map(|o| o.to_string()).unwrap_or_default(),
                    ahead,
                    behind,
                })
            })
    } else {
        None
    };

    let push = if head_kind == "branch" {
        resolve_push_target(
            &repo,
            &head_name,
            upstream.as_ref().map(|u| u.name.as_str()),
            head_oid,
        )
    } else {
        None
    };

    encode(&HeadInfo {
        root,
        git_dir,
        bare,
        head: HeadDetail {
            kind: head_kind,
            name: head_name,
            oid: head_oid.map(|o| o.to_string()).unwrap_or_default(),
            short_oid: head_short_oid,
            subject: head_subject,
        },
        upstream,
        push,
    })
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
                let binary = !submodule && is_binary_workdir_file(&repo, &raw_path);
                untracked.push(FileEntry {
                    path: raw_path,
                    old_path: None,
                    status: "new",
                    binary,
                    submodule,
                });
            }
        }

        untracked.sort_by(|a, b| a.path.cmp(&b.path));
        unstaged.sort_by(|a, b| a.path.cmp(&b.path));
        staged.sort_by(|a, b| a.path.cmp(&b.path));
    }

    encode(&ChangesInfo {
        untracked,
        unstaged,
        staged,
    })
}

pub(crate) fn stashes(directory: &Path) -> Result<Vec<u8>, Error> {
    let mut repo = Repository::discover(directory)?;
    let mut raw = Vec::new();
    let _ = repo.stash_foreach(|index, message, oid| {
        raw.push((index, message.to_string(), *oid));
        true
    });

    let mut entries = Vec::with_capacity(raw.len());
    for (index, message, oid) in raw {
        entries.push(StashEntry {
            index,
            oid: oid.to_string(),
            short_oid: short_oid(&repo, oid),
            message,
        });
    }
    encode(&entries)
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
        commits.push(CommitEntry {
            oid: oid.to_string(),
            short_oid: short_oid(&repo, oid),
            subject: repo
                .find_commit(oid)
                .map(|c| commit_summary_bytes(&c))
                .unwrap_or_default(),
        });
    }
    encode(&commits)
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
        return encode(&DiffFileInfo {
            path: file_path.to_vec(),
            old_path: old_path.filter(|p| !p.is_empty()).map(|p| p.to_vec()),
            status: "modified",
            binary: false,
            submodule: submodules.contains(file_path),
            truncated: false,
            total_lines: 0,
            hunks: Vec::new(),
        });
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
    let status = delta_status_name(delta.status());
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

    encode(&DiffFileInfo {
        path: res_path.to_vec(),
        old_path: res_old_path.map(|p| p.to_vec()),
        status,
        binary,
        submodule,
        truncated,
        total_lines,
        hunks,
    })
}

#[derive(Serialize)]
struct FileFingerprint {
    #[serde(skip_serializing_if = "Option::is_none")]
    workdir_oid: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    index_oid: Option<String>,
    workdir_mode: u32,
    index_mode: u32,
}

#[derive(Serialize)]
struct DiffLineItemV1 {
    origin: char,
    #[serde(skip_serializing_if = "Option::is_none")]
    old_lineno: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    new_lineno: Option<u32>,
    #[serde(with = "serde_bytes")]
    content: Vec<u8>,
    eol: &'static str,
}

#[derive(Serialize)]
struct DiffHunkItemV1 {
    #[serde(with = "serde_bytes")]
    header: Vec<u8>,
    old_start: u32,
    old_lines: u32,
    new_start: u32,
    new_lines: u32,
    lines: Vec<DiffLineItemV1>,
}

#[derive(Serialize)]
struct DiffFileInfoV1 {
    #[serde(with = "serde_bytes")]
    path: Vec<u8>,
    #[serde(skip_serializing_if = "Option::is_none", with = "serde_bytes")]
    old_path: Option<Vec<u8>>,
    status: &'static str,
    binary: bool,
    submodule: bool,
    is_symlink: bool,
    is_dir: bool,
    mode_only: bool,
    untracked: bool,
    old_mode: u32,
    new_mode: u32,
    truncated: bool,
    total_lines: usize,
    hunks: Vec<DiffHunkItemV1>,
    fingerprint: FileFingerprint,
}

fn file_mode_value(mode: FileMode) -> u32 {
    match mode {
        FileMode::Blob => 0o100644,
        FileMode::BlobGroupWritable => 0o100664,
        FileMode::BlobExecutable => 0o100755,
        FileMode::Link => 0o120000,
        FileMode::Commit => 0o160000,
        FileMode::Tree => 0o040000,
        FileMode::Unreadable => 0,
    }
}

fn is_executable_meta(meta: &std::fs::Metadata) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        let _ = meta;
        false
    }
}

fn symlink_target_bytes(path: &Path) -> Option<Vec<u8>> {
    let target = std::fs::read_link(path).ok()?;
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        Some(target.as_os_str().as_bytes().to_vec())
    }
    #[cfg(not(unix))]
    {
        Some(target.to_string_lossy().into_owned().into_bytes())
    }
}

fn split_content_and_eol(raw: &[u8]) -> (&[u8], &'static str) {
    if raw.ends_with(b"\r\n") {
        (&raw[..raw.len() - 2], "\r\n")
    } else if raw.ends_with(b"\n") {
        (&raw[..raw.len() - 1], "\n")
    } else {
        (raw, "")
    }
}

fn compute_file_fingerprint(
    repo: &Repository,
    file_path: &[u8],
    submodules: &HashSet<Vec<u8>>,
) -> FileFingerprint {
    let mut index_oid = None;
    let mut index_mode = 0u32;
    if let Ok(index) = repo.index()
        && let Some(entry) = index.get_path(bytes_to_path(file_path), 0)
    {
        index_oid = Some(entry.id.to_string());
        index_mode = entry.mode;
    }

    let mut workdir_oid = None;
    let mut workdir_mode = 0u32;
    if let Some(workdir) = repo.workdir() {
        let full = workdir.join(bytes_to_path(file_path));
        if let Ok(meta) = std::fs::symlink_metadata(&full) {
            let ftype = meta.file_type();
            if ftype.is_symlink() {
                workdir_mode = 0o120000;
                if let Some(target_bytes) = symlink_target_bytes(&full)
                    && let Ok(oid) = Oid::hash_object(ObjectType::Blob, &target_bytes)
                {
                    workdir_oid = Some(oid.to_string());
                }
            } else if meta.is_file() {
                workdir_mode = if is_executable_meta(&meta) {
                    0o100755
                } else {
                    0o100644
                };
                if let Ok(oid) = Oid::hash_file(ObjectType::Blob, &full) {
                    workdir_oid = Some(oid.to_string());
                }
            } else if meta.is_dir() {
                workdir_mode = if submodules.contains(file_path) {
                    0o160000
                } else {
                    0o040000
                };
            }
        }
    }

    FileFingerprint {
        workdir_oid,
        index_oid,
        workdir_mode,
        index_mode,
    }
}

pub(crate) fn file_fingerprint_v1(directory: &Path, file_path: &[u8]) -> Result<Vec<u8>, Error> {
    let repo = Repository::discover(directory)?;
    let submodules = collect_submodule_paths(&repo);
    encode(&compute_file_fingerprint(&repo, file_path, &submodules))
}

fn diff_untracked_file_v1(
    repo: &Repository,
    file_path: &[u8],
    byte_limit: usize,
    submodules: &HashSet<Vec<u8>>,
    fingerprint: FileFingerprint,
) -> Result<Vec<u8>, Error> {
    let mut binary = false;
    let mut submodule = submodules.contains(file_path);
    let mut is_symlink = false;
    let mut is_dir = false;
    let mut new_mode = 0u32;
    let mut truncated = false;
    let mut total_lines = 0usize;
    let mut hunks = Vec::new();

    if let Some(workdir) = repo.workdir() {
        let full = workdir.join(bytes_to_path(file_path));
        if let Ok(meta) = std::fs::symlink_metadata(&full) {
            let ftype = meta.file_type();
            if ftype.is_symlink() {
                is_symlink = true;
                new_mode = 0o120000;
            } else if meta.is_dir() {
                if submodule {
                    new_mode = 0o160000;
                } else {
                    is_dir = true;
                    new_mode = 0o040000;
                }
            } else if meta.is_file() {
                submodule = false;
                new_mode = if is_executable_meta(&meta) {
                    0o100755
                } else {
                    0o100644
                };
                binary = is_binary_workdir_file(repo, file_path);
                if !binary
                    && let Ok(bytes) = std::fs::read(&full)
                    && !bytes.is_empty()
                {
                    let mut lines = Vec::new();
                    let mut accumulated_bytes = 0usize;
                    let mut start = 0usize;
                    let mut lineno = 0u32;
                    while start < bytes.len() {
                        let end = match bytes[start..].iter().position(|&b| b == b'\n') {
                            Some(pos) => start + pos + 1,
                            None => bytes.len(),
                        };
                        let (content, eol) = split_content_and_eol(&bytes[start..end]);
                        start = end;
                        total_lines += 1;
                        lineno += 1;
                        if accumulated_bytes + content.len() > byte_limit && !lines.is_empty() {
                            truncated = true;
                            break;
                        }
                        accumulated_bytes += content.len() + eol.len() + 1;
                        lines.push(DiffLineItemV1 {
                            origin: '+',
                            old_lineno: None,
                            new_lineno: Some(lineno),
                            content: content.to_vec(),
                            eol,
                        });
                    }
                    if !lines.is_empty() {
                        let count = lines.len() as u32;
                        hunks.push(DiffHunkItemV1 {
                            header: format!("@@ -0,0 +1,{count} @@").into_bytes(),
                            old_start: 0,
                            old_lines: 0,
                            new_start: 1,
                            new_lines: count,
                            lines,
                        });
                    }
                }
            }
        }
    }

    encode(&DiffFileInfoV1 {
        path: file_path.to_vec(),
        old_path: None,
        status: "new",
        binary,
        submodule,
        is_symlink,
        is_dir,
        mode_only: false,
        untracked: true,
        old_mode: 0,
        new_mode,
        truncated,
        total_lines,
        hunks,
        fingerprint,
    })
}

pub(crate) fn diff_file_v1(
    directory: &Path,
    file_path: &[u8],
    old_path: Option<&[u8]>,
    staged: bool,
    untracked: bool,
    context_lines: u32,
    max_bytes: usize,
) -> Result<Vec<u8>, Error> {
    let repo = Repository::discover(directory)?;
    let byte_limit = if max_bytes == 0 {
        DEFAULT_MAX_DIFF_BYTES
    } else {
        max_bytes
    };
    let submodules = collect_submodule_paths(&repo);
    let fingerprint = compute_file_fingerprint(&repo, file_path, &submodules);

    if untracked && !staged {
        return diff_untracked_file_v1(&repo, file_path, byte_limit, &submodules, fingerprint);
    }

    let mut opts = DiffOptions::new();
    opts.disable_pathspec_match(true)
        .include_typechange(true)
        .include_typechange_trees(true)
        .ignore_submodules(false)
        .context_lines(context_lines);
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
        return encode(&DiffFileInfoV1 {
            path: file_path.to_vec(),
            old_path: old_path.filter(|p| !p.is_empty()).map(|p| p.to_vec()),
            status: "modified",
            binary: false,
            submodule: submodules.contains(file_path),
            is_symlink: false,
            is_dir: false,
            mode_only: false,
            untracked: false,
            old_mode: 0,
            new_mode: 0,
            truncated: false,
            total_lines: 0,
            hunks: Vec::new(),
            fingerprint,
        });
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
    let status = delta_status_name(delta.status());
    let old_mode = file_mode_value(delta.old_file().mode());
    let new_mode = file_mode_value(delta.new_file().mode());
    let is_symlink = old_mode == 0o120000 || new_mode == 0o120000;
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
        && !is_symlink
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
                let origin = line.origin();
                // Drop synthetic EOF-newline markers ('=', '>', '<'); each real
                // line carries an explicit `eol` ("", "\n", or "\r\n").
                if origin != ' ' && origin != '+' && origin != '-' {
                    continue;
                }
                let (content, eol) = split_content_and_eol(line.content());
                total_lines += 1;
                if accumulated_bytes + content.len() > byte_limit {
                    truncated = true;
                    hit_limit = true;
                    break;
                }
                accumulated_bytes += content.len() + eol.len() + 1;
                lines.push(DiffLineItemV1 {
                    origin,
                    old_lineno: line.old_lineno(),
                    new_lineno: line.new_lineno(),
                    content: content.to_vec(),
                    eol,
                });
            }

            hunks.push(DiffHunkItemV1 {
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

    let mode_only = !binary
        && !submodule
        && !is_symlink
        && hunks.is_empty()
        && old_mode != 0
        && new_mode != 0
        && old_mode != new_mode;

    encode(&DiffFileInfoV1 {
        path: res_path.to_vec(),
        old_path: res_old_path.map(|p| p.to_vec()),
        status,
        binary,
        submodule,
        is_symlink,
        is_dir: false,
        mode_only,
        untracked: false,
        old_mode,
        new_mode,
        truncated,
        total_lines,
        hunks,
        fingerprint,
    })
}

#[derive(Serialize)]
struct WriteResult {
    ok: bool,
    count: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

fn encode_write_err(msg: impl Into<String>) -> Result<Vec<u8>, Error> {
    encode(&WriteResult {
        ok: false,
        count: 0,
        error: Some(msg.into()),
    })
}

fn decode_paths_mpack(paths_mpack: &[u8]) -> Result<Vec<Vec<u8>>, String> {
    let raw: Vec<serde_bytes::ByteBuf> =
        rmp_serde::from_slice(paths_mpack).map_err(|e| format!("invalid path list: {e}"))?;
    Ok(raw.into_iter().map(|b| b.into_vec()).collect())
}

fn stage_dir_recursive(
    repo: &Repository,
    index: &mut git2::Index,
    workdir: &Path,
    rel_dir: &Path,
    submodules: &HashSet<Vec<u8>>,
    count: &mut usize,
) -> Result<(), Error> {
    let full_dir = workdir.join(rel_dir);
    let entries = std::fs::read_dir(&full_dir).map_err(|e| Error::from_str(&e.to_string()))?;
    for entry_res in entries {
        let entry = entry_res.map_err(|e| Error::from_str(&e.to_string()))?;
        let name = entry.file_name();
        if name == ".git" {
            continue;
        }
        let child_rel = rel_dir.join(&name);
        if repo.is_path_ignored(&child_rel).unwrap_or(false) {
            continue;
        }
        let child_bytes = child_rel.as_os_str().as_encoded_bytes();
        let meta =
            std::fs::symlink_metadata(entry.path()).map_err(|e| Error::from_str(&e.to_string()))?;
        if meta.is_dir() && !submodules.contains(child_bytes) {
            stage_dir_recursive(repo, index, workdir, &child_rel, submodules, count)?;
        } else {
            let _ = index.conflict_remove(&child_rel);
            index.add_path(&child_rel)?;
            *count += 1;
        }
    }
    Ok(())
}

fn stage_single_path(
    repo: &Repository,
    index: &mut git2::Index,
    workdir: &Path,
    submodules: &HashSet<Vec<u8>>,
    raw_path: &[u8],
) -> Result<usize, Error> {
    if raw_path.is_empty() {
        return Ok(0);
    }
    let rel = bytes_to_path(raw_path);
    let full = workdir.join(rel);
    match std::fs::symlink_metadata(&full) {
        Ok(meta) if meta.is_dir() && !submodules.contains(raw_path) => {
            let mut count = 0usize;
            stage_dir_recursive(repo, index, workdir, rel, submodules, &mut count)?;
            Ok(count)
        }
        Ok(_) => {
            let _ = index.conflict_remove(rel);
            index.add_path(rel)?;
            Ok(1)
        }
        Err(_) => {
            let _ = index.conflict_remove(rel);
            match index.remove_path(rel) {
                Ok(()) => Ok(1),
                Err(err) if err.code() == ErrorCode::NotFound => Ok(0),
                Err(err) => Err(err),
            }
        }
    }
}

fn resolve_head_tree(repo: &Repository) -> Result<Option<git2::Tree<'_>>, Error> {
    match repo.head() {
        Ok(head) => Ok(Some(head.peel_to_tree()?)),
        Err(err) if err.code() == ErrorCode::UnbornBranch => Ok(None),
        Err(err) => Err(err),
    }
}

fn make_index_entry(path: &[u8], entry: &git2::TreeEntry<'_>) -> git2::IndexEntry {
    git2::IndexEntry {
        ctime: git2::IndexTime::new(0, 0),
        mtime: git2::IndexTime::new(0, 0),
        dev: 0,
        ino: 0,
        mode: entry.filemode() as u32,
        uid: 0,
        gid: 0,
        file_size: 0,
        id: entry.id(),
        flags: 0,
        flags_extended: 0,
        path: path.to_vec(),
    }
}

pub(crate) fn stage_paths_v1(directory: &Path, paths_mpack: &[u8]) -> Result<Vec<u8>, Error> {
    if paths_mpack.is_empty() {
        return encode(&WriteResult {
            ok: true,
            count: 0,
            error: None,
        });
    }
    let paths = match decode_paths_mpack(paths_mpack) {
        Ok(p) => p,
        Err(msg) => return encode_write_err(msg),
    };
    if paths.is_empty() {
        return encode(&WriteResult {
            ok: true,
            count: 0,
            error: None,
        });
    }
    let repo = match Repository::discover(directory) {
        Ok(r) => r,
        Err(err) => return encode_write_err(err.message().to_string()),
    };
    let Some(workdir) = repo.workdir().map(|p| p.to_path_buf()) else {
        return encode_write_err("cannot stage in a bare repository");
    };
    let submodules = collect_submodule_paths(&repo);
    let mut index = match repo.index() {
        Ok(i) => i,
        Err(err) => return encode_write_err(err.message().to_string()),
    };
    let mut count = 0usize;
    for raw in &paths {
        match stage_single_path(&repo, &mut index, &workdir, &submodules, raw) {
            Ok(n) => count += n,
            Err(err) => return encode_write_err(err.message().to_string()),
        }
    }
    if let Err(err) = index.write() {
        return encode_write_err(err.message().to_string());
    }
    encode(&WriteResult {
        ok: true,
        count,
        error: None,
    })
}

pub(crate) fn stage_all_v1(directory: &Path) -> Result<Vec<u8>, Error> {
    let repo = match Repository::discover(directory) {
        Ok(r) => r,
        Err(err) => return encode_write_err(err.message().to_string()),
    };
    let Some(workdir) = repo.workdir().map(|p| p.to_path_buf()) else {
        return encode_write_err("cannot stage in a bare repository");
    };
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
    let statuses = match repo.statuses(Some(&mut opts)) {
        Ok(s) => s,
        Err(err) => return encode_write_err(err.message().to_string()),
    };
    let mut paths = Vec::new();
    let mut seen = HashSet::new();
    for entry in statuses.iter() {
        let flags = entry.status();
        let needs_stage = flags.is_conflicted()
            || flags.is_wt_new()
            || flags.is_wt_modified()
            || flags.is_wt_deleted()
            || flags.is_wt_renamed()
            || flags.is_wt_typechange();
        if !needs_stage {
            continue;
        }
        if let Some(d) = entry.index_to_workdir() {
            if let Some(op) = d.old_file().path_bytes()
                && seen.insert(op.to_vec())
            {
                paths.push(op.to_vec());
            }
            if let Some(np) = d.new_file().path_bytes()
                && seen.insert(np.to_vec())
            {
                paths.push(np.to_vec());
            }
        }
        let raw = entry.path_bytes().to_vec();
        if seen.insert(raw.clone()) {
            paths.push(raw);
        }
    }
    if paths.is_empty() {
        return encode(&WriteResult {
            ok: true,
            count: 0,
            error: None,
        });
    }
    let mut index = match repo.index() {
        Ok(i) => i,
        Err(err) => return encode_write_err(err.message().to_string()),
    };
    let mut count = 0usize;
    for raw in &paths {
        match stage_single_path(&repo, &mut index, &workdir, &submodules, raw) {
            Ok(n) => count += n,
            Err(err) => return encode_write_err(err.message().to_string()),
        }
    }
    if let Err(err) = index.write() {
        return encode_write_err(err.message().to_string());
    }
    encode(&WriteResult {
        ok: true,
        count,
        error: None,
    })
}

pub(crate) fn unstage_paths_v1(directory: &Path, paths_mpack: &[u8]) -> Result<Vec<u8>, Error> {
    if paths_mpack.is_empty() {
        return encode(&WriteResult {
            ok: true,
            count: 0,
            error: None,
        });
    }
    let paths = match decode_paths_mpack(paths_mpack) {
        Ok(p) => p,
        Err(msg) => return encode_write_err(msg),
    };
    if paths.is_empty() {
        return encode(&WriteResult {
            ok: true,
            count: 0,
            error: None,
        });
    }
    let repo = match Repository::discover(directory) {
        Ok(r) => r,
        Err(err) => return encode_write_err(err.message().to_string()),
    };
    if repo.is_bare() {
        return encode_write_err("cannot unstage in a bare repository");
    }
    let head_tree = match resolve_head_tree(&repo) {
        Ok(t) => t,
        Err(err) => return encode_write_err(err.message().to_string()),
    };
    let mut index = match repo.index() {
        Ok(i) => i,
        Err(err) => return encode_write_err(err.message().to_string()),
    };
    let mut count = 0usize;
    for raw in &paths {
        if raw.is_empty() {
            continue;
        }
        let rel = bytes_to_path(raw);
        let _ = index.conflict_remove(rel);
        if let Some(tree) = head_tree.as_ref()
            && let Ok(tree_entry) = tree.get_path(rel)
        {
            let entry = make_index_entry(raw, &tree_entry);
            if let Err(err) = index.add(&entry) {
                return encode_write_err(err.message().to_string());
            }
            count += 1;
        } else {
            match index.remove_path(rel) {
                Ok(()) => count += 1,
                Err(err) if err.code() == ErrorCode::NotFound => {}
                Err(err) => return encode_write_err(err.message().to_string()),
            }
        }
    }
    if let Err(err) = index.write() {
        return encode_write_err(err.message().to_string());
    }
    encode(&WriteResult {
        ok: true,
        count,
        error: None,
    })
}

pub(crate) fn unstage_all_v1(directory: &Path) -> Result<Vec<u8>, Error> {
    let repo = match Repository::discover(directory) {
        Ok(r) => r,
        Err(err) => return encode_write_err(err.message().to_string()),
    };
    if repo.is_bare() {
        return encode_write_err("cannot unstage in a bare repository");
    }
    let head_tree = match resolve_head_tree(&repo) {
        Ok(t) => t,
        Err(err) => return encode_write_err(err.message().to_string()),
    };
    let mut opts = StatusOptions::new();
    opts.include_untracked(false)
        .include_ignored(false)
        .renames_head_to_index(true)
        .include_unmodified(false)
        .update_index(false);
    let count = repo
        .statuses(Some(&mut opts))
        .map(|statuses| {
            statuses
                .iter()
                .filter(|e| {
                    let f = e.status();
                    f.is_index_new()
                        || f.is_index_modified()
                        || f.is_index_deleted()
                        || f.is_index_renamed()
                        || f.is_index_typechange()
                })
                .count()
        })
        .unwrap_or(0);
    let mut index = match repo.index() {
        Ok(i) => i,
        Err(err) => return encode_write_err(err.message().to_string()),
    };
    let op_res = if let Some(tree) = head_tree.as_ref() {
        index.read_tree(tree)
    } else {
        index.clear()
    };
    if let Err(err) = op_res {
        return encode_write_err(err.message().to_string());
    }
    if let Err(err) = index.write() {
        return encode_write_err(err.message().to_string());
    }
    encode(&WriteResult {
        ok: true,
        count,
        error: None,
    })
}
