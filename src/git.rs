//! Repository discovery, branch/status summaries, and generic structured Git
//! queries (head, working-tree changes, stashes, revwalk, and single-file diff).
//! Lookups run synchronously; Lua wrappers execute them in libuv workers.
//! Structured queries serialize RFC 8259 JSON so no Rust allocations cross the
//! C ABI boundary and no extra Cargo dependencies are required.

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

struct JsonWriter {
    buf: String,
}

impl JsonWriter {
    fn new() -> Self {
        Self { buf: String::new() }
    }

    fn into_string(self) -> String {
        self.buf
    }

    fn push_raw(&mut self, s: &str) {
        self.buf.push_str(s);
    }

    fn push_bool(&mut self, v: bool) {
        self.buf.push_str(if v { "true" } else { "false" });
    }

    fn push_usize(&mut self, v: usize) {
        use std::fmt::Write;
        let _ = write!(&mut self.buf, "{v}");
    }

    fn push_u32(&mut self, v: u32) {
        use std::fmt::Write;
        let _ = write!(&mut self.buf, "{v}");
    }

    fn push_opt_u32(&mut self, v: Option<u32>) {
        match v {
            Some(n) => self.push_u32(n),
            None => self.buf.push_str("null"),
        }
    }

    fn push_str(&mut self, s: &str) {
        self.buf.push('"');
        for ch in s.chars() {
            match ch {
                '"' => self.buf.push_str("\\\""),
                '\\' => self.buf.push_str("\\\\"),
                '\x08' => self.buf.push_str("\\b"),
                '\x0c' => self.buf.push_str("\\f"),
                '\n' => self.buf.push_str("\\n"),
                '\r' => self.buf.push_str("\\r"),
                '\t' => self.buf.push_str("\\t"),
                c if (c as u32) < 0x20 => {
                    use std::fmt::Write;
                    let _ = write!(&mut self.buf, "\\u{:04x}", c as u32);
                }
                c => self.buf.push(c),
            }
        }
        self.buf.push('"');
    }

    fn push_bytes(&mut self, bytes: &[u8]) {
        let s = String::from_utf8_lossy(bytes);
        self.push_str(&s);
    }

    fn push_opt_bytes(&mut self, bytes: Option<&[u8]>) {
        match bytes {
            Some(b) => self.push_bytes(b),
            None => self.buf.push_str("null"),
        }
    }

    fn push_key(&mut self, key: &str, first: &mut bool) {
        if !*first {
            self.buf.push(',');
        }
        *first = false;
        self.push_str(key);
        self.buf.push(':');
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

fn short_oid(repo: &Repository, oid: Oid) -> String {
    if let Ok(obj) = repo.find_object(oid, None)
        && let Ok(short) = obj.short_id()
    {
        return String::from_utf8_lossy(&short).into_owned();
    }
    let full = oid.to_string();
    full.chars().take(7).collect()
}

fn commit_summary(commit: &Commit<'_>) -> String {
    commit
        .summary_bytes()
        .map(|b| String::from_utf8_lossy(b).into_owned())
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
        Delta::Added => "new",
        Delta::Deleted => "deleted",
        Delta::Modified => "modified",
        Delta::Renamed => "renamed",
        Delta::Copied => "copied",
        Delta::Typechange => "typechange",
        Delta::Conflicted => "conflict",
        Delta::Untracked => "new",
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
    oid: String,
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
        oid: target_oid.map(|o| o.to_string()).unwrap_or_default(),
        ahead,
        behind,
    })
}

fn write_file_entries(jw: &mut JsonWriter, entries: &[FileEntry]) {
    jw.push_raw("[");
    for (i, entry) in entries.iter().enumerate() {
        if i > 0 {
            jw.push_raw(",");
        }
        jw.push_raw("{");
        let mut first = true;
        jw.push_key("path", &mut first);
        jw.push_bytes(&entry.path);
        jw.push_key("old_path", &mut first);
        jw.push_opt_bytes(entry.old_path.as_deref());
        jw.push_key("status", &mut first);
        jw.push_str(entry.status);
        jw.push_key("binary", &mut first);
        jw.push_bool(entry.binary);
        jw.push_key("submodule", &mut first);
        jw.push_bool(entry.submodule);
        jw.push_raw("}");
    }
    jw.push_raw("]");
}

fn write_ref_info(jw: &mut JsonWriter, info: Option<&RefInfo>) {
    match info {
        None => jw.push_raw("null"),
        Some(r) => {
            jw.push_raw("{");
            let mut first = true;
            jw.push_key("name", &mut first);
            jw.push_str(&r.name);
            jw.push_key("oid", &mut first);
            jw.push_str(&r.oid);
            jw.push_key("ahead", &mut first);
            jw.push_usize(r.ahead);
            jw.push_key("behind", &mut first);
            jw.push_usize(r.behind);
            jw.push_raw("}");
        }
    }
}

pub(crate) fn discover(directory: &Path) -> Result<String, Error> {
    let repo = Repository::discover(directory)?;
    let mut jw = JsonWriter::new();
    let mut first = true;
    jw.push_raw("{");
    jw.push_key("root", &mut first);
    jw.push_str(&repo_root_string(&repo));
    jw.push_key("git_dir", &mut first);
    jw.push_str(&canonical_path_string(repo.path()));
    jw.push_key("bare", &mut first);
    jw.push_bool(repo.is_bare());
    jw.push_raw("}");
    Ok(jw.into_string())
}

pub(crate) fn head(directory: &Path) -> Result<String, Error> {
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
            let subject = commit.as_ref().map(commit_summary).unwrap_or_default();
            if repo.head_detached().unwrap_or(false) {
                ("detached", short.clone(), oid, short, subject)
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
            ("unborn", name, None, String::new(), String::new())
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
                    oid: up_oid.map(|o| o.to_string()).unwrap_or_default(),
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

    let mut jw = JsonWriter::new();
    let mut first = true;
    jw.push_raw("{");
    jw.push_key("root", &mut first);
    jw.push_str(&root);
    jw.push_key("git_dir", &mut first);
    jw.push_str(&git_dir);
    jw.push_key("bare", &mut first);
    jw.push_bool(bare);

    jw.push_key("head", &mut first);
    jw.push_raw("{");
    let mut hf = true;
    jw.push_key("kind", &mut hf);
    jw.push_str(head_kind);
    jw.push_key("name", &mut hf);
    jw.push_str(&head_name);
    jw.push_key("oid", &mut hf);
    jw.push_str(&head_oid.map(|o| o.to_string()).unwrap_or_default());
    jw.push_key("short_oid", &mut hf);
    jw.push_str(&head_short_oid);
    jw.push_key("subject", &mut hf);
    jw.push_str(&head_subject);
    jw.push_raw("}");

    jw.push_key("upstream", &mut first);
    write_ref_info(&mut jw, upstream_info.as_ref());

    jw.push_key("push", &mut first);
    write_ref_info(&mut jw, push_info.as_ref());
    jw.push_raw("}");
    Ok(jw.into_string())
}

pub(crate) fn changes(directory: &Path) -> Result<String, Error> {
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

    let mut jw = JsonWriter::new();
    let mut first = true;
    jw.push_raw("{");
    jw.push_key("untracked", &mut first);
    write_file_entries(&mut jw, &untracked);
    jw.push_key("unstaged", &mut first);
    write_file_entries(&mut jw, &unstaged);
    jw.push_key("staged", &mut first);
    write_file_entries(&mut jw, &staged);
    jw.push_raw("}");
    Ok(jw.into_string())
}

pub(crate) fn stashes(directory: &Path) -> Result<String, Error> {
    let mut repo = Repository::discover(directory)?;
    let mut raw = Vec::new();
    let _ = repo.stash_foreach(|index, message, oid| {
        raw.push((index, message.to_string(), *oid));
        true
    });

    let mut jw = JsonWriter::new();
    jw.push_raw("[");
    for (i, (index, message, oid)) in raw.into_iter().enumerate() {
        if i > 0 {
            jw.push_raw(",");
        }
        jw.push_raw("{");
        let mut first = true;
        jw.push_key("index", &mut first);
        jw.push_usize(index);
        jw.push_key("oid", &mut first);
        jw.push_str(&oid.to_string());
        jw.push_key("short_oid", &mut first);
        jw.push_str(&short_oid(&repo, oid));
        jw.push_key("message", &mut first);
        jw.push_str(&message);
        jw.push_raw("}");
    }
    jw.push_raw("]");
    Ok(jw.into_string())
}

pub(crate) fn revwalk(
    directory: &Path,
    include_ref: Option<&str>,
    exclude_ref: Option<&str>,
    limit: usize,
) -> Result<String, Error> {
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

    let mut jw = JsonWriter::new();
    jw.push_raw("[");
    for (i, item) in walk.take(max_items).enumerate() {
        let Ok(oid) = item else {
            break;
        };
        if i > 0 {
            jw.push_raw(",");
        }
        let subject = repo
            .find_commit(oid)
            .map(|c| commit_summary(&c))
            .unwrap_or_default();
        jw.push_raw("{");
        let mut first = true;
        jw.push_key("oid", &mut first);
        jw.push_str(&oid.to_string());
        jw.push_key("short_oid", &mut first);
        jw.push_str(&short_oid(&repo, oid));
        jw.push_key("subject", &mut first);
        jw.push_str(&subject);
        jw.push_raw("}");
    }
    jw.push_raw("]");
    Ok(jw.into_string())
}

pub(crate) fn diff_file(
    directory: &Path,
    file_path: &[u8],
    old_path: Option<&[u8]>,
    staged: bool,
    max_bytes: usize,
) -> Result<String, Error> {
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

    let mut jw = JsonWriter::new();
    let mut first = true;
    jw.push_raw("{");

    let Some(idx) = target_idx else {
        jw.push_key("path", &mut first);
        jw.push_bytes(file_path);
        jw.push_key("old_path", &mut first);
        jw.push_opt_bytes(old_path.filter(|p| !p.is_empty()));
        jw.push_key("status", &mut first);
        jw.push_str("modified");
        jw.push_key("binary", &mut first);
        jw.push_bool(false);
        jw.push_key("submodule", &mut first);
        jw.push_bool(submodules.contains(file_path));
        jw.push_key("truncated", &mut first);
        jw.push_bool(false);
        jw.push_key("total_lines", &mut first);
        jw.push_usize(0);
        jw.push_key("hunks", &mut first);
        jw.push_raw("[]}");
        return Ok(jw.into_string());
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

    jw.push_key("path", &mut first);
    jw.push_bytes(res_path);
    jw.push_key("old_path", &mut first);
    jw.push_opt_bytes(res_old_path);
    jw.push_key("status", &mut first);
    jw.push_str(status_str);
    jw.push_key("binary", &mut first);
    jw.push_bool(binary);
    jw.push_key("submodule", &mut first);
    jw.push_bool(submodule);

    let mut truncated = false;
    let mut total_lines = 0usize;
    let mut accumulated_bytes = 0usize;
    let mut hunks_json = JsonWriter::new();
    hunks_json.push_raw("[");

    if !binary
        && !submodule
        && let Ok(Some(patch)) = Patch::from_diff(&diff, idx)
    {
        let num_hunks = patch.num_hunks();
        let mut emitted_hunks = 0usize;
        'outer: for h_idx in 0..num_hunks {
            let Ok((hunk, num_lines)) = patch.hunk(h_idx) else {
                continue;
            };
            let header = String::from_utf8_lossy(hunk.header())
                .trim_end_matches(['\r', '\n'])
                .to_string();
            if accumulated_bytes + header.len() > byte_limit && total_lines > 0 {
                truncated = true;
                break;
            }
            accumulated_bytes += header.len();

            if emitted_hunks > 0 {
                hunks_json.push_raw(",");
            }
            emitted_hunks += 1;
            hunks_json.push_raw("{");
            let mut hf = true;
            hunks_json.push_key("header", &mut hf);
            hunks_json.push_str(&header);
            hunks_json.push_key("old_start", &mut hf);
            hunks_json.push_u32(hunk.old_start());
            hunks_json.push_key("old_lines", &mut hf);
            hunks_json.push_u32(hunk.old_lines());
            hunks_json.push_key("new_start", &mut hf);
            hunks_json.push_u32(hunk.new_start());
            hunks_json.push_key("new_lines", &mut hf);
            hunks_json.push_u32(hunk.new_lines());
            hunks_json.push_key("lines", &mut hf);
            hunks_json.push_raw("[");

            let mut emitted_lines = 0usize;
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
                    hunks_json.push_raw("]}");
                    break 'outer;
                }
                accumulated_bytes += content.len() + 1;
                if emitted_lines > 0 {
                    hunks_json.push_raw(",");
                }
                emitted_lines += 1;
                hunks_json.push_raw("{");
                let mut lf = true;
                hunks_json.push_key("origin", &mut lf);
                let origin_char = line.origin();
                let mut obuf = [0u8; 4];
                hunks_json.push_str(origin_char.encode_utf8(&mut obuf));
                hunks_json.push_key("old_lineno", &mut lf);
                hunks_json.push_opt_u32(line.old_lineno());
                hunks_json.push_key("new_lineno", &mut lf);
                hunks_json.push_opt_u32(line.new_lineno());
                hunks_json.push_key("content", &mut lf);
                hunks_json.push_bytes(content);
                hunks_json.push_raw("}");
            }
            hunks_json.push_raw("]}");
        }
    }
    hunks_json.push_raw("]");

    jw.push_key("truncated", &mut first);
    jw.push_bool(truncated);
    jw.push_key("total_lines", &mut first);
    jw.push_usize(total_lines);
    jw.push_key("hunks", &mut first);
    jw.push_raw(&hunks_json.into_string());
    jw.push_raw("}");

    Ok(jw.into_string())
}
