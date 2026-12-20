//! Byte-preserving records for the interactive Git status view.
use git2::{Branch, Delta, Oid, ReferenceType, Repository, StatusOptions};
use std::collections::HashMap;
use std::path::Path;

#[derive(Default)]
struct CommitDecorations {
    head_label: Option<String>,
    tags: Vec<String>,
    branches: Vec<String>,
    remotes: Vec<String>,
    has_stash: bool,
}

impl CommitDecorations {
    fn format(&mut self) -> String {
        self.tags.sort();
        self.branches.sort();
        self.remotes.sort();
        let mut parts = Vec::new();
        if let Some(head) = &self.head_label {
            parts.push(head.as_str());
        }
        for tag in &self.tags {
            parts.push(tag.as_str());
        }
        for branch in &self.branches {
            parts.push(branch.as_str());
        }
        for remote in &self.remotes {
            parts.push(remote.as_str());
        }
        if self.has_stash {
            parts.push("refs/stash");
        }
        parts.join(", ")
    }
}

fn collect_decorations(repo: &Repository) -> Result<HashMap<Oid, String>, git2::Error> {
    let mut map: HashMap<Oid, CommitDecorations> = HashMap::new();
    let mut head_branch_ref: Option<String> = None;
    if let Ok(head_ref) = repo.find_reference("HEAD") {
        if let Some(target_bytes) = head_ref.symbolic_target_bytes() {
            let target = String::from_utf8_lossy(target_bytes).into_owned();
            if let Some(head_branch) = target.strip_prefix("refs/heads/") {
                let label = format!("HEAD -> {head_branch}");
                head_branch_ref = Some(target);
                if let Ok(commit) = head_ref.peel_to_commit() {
                    map.entry(commit.id()).or_default().head_label = Some(label);
                }
            } else if let Ok(commit) = head_ref.peel_to_commit() {
                map.entry(commit.id()).or_default().head_label = Some("HEAD".to_string());
            }
        } else if let Ok(commit) = head_ref.peel_to_commit() {
            map.entry(commit.id()).or_default().head_label = Some("HEAD".to_string());
        }
    }
    for entry in repo.references()? {
        let Ok(r) = entry else {
            continue;
        };
        let name = String::from_utf8_lossy(r.name_bytes());
        if let Some(branch) = name.strip_prefix("refs/heads/") {
            if Some(name.as_ref()) == head_branch_ref.as_deref() {
                continue;
            }
            if let Ok(commit) = r.peel_to_commit() {
                map.entry(commit.id())
                    .or_default()
                    .branches
                    .push(branch.to_string());
            }
        } else if let Some(tag) = name.strip_prefix("refs/tags/") {
            if let Ok(commit) = r.peel_to_commit() {
                map.entry(commit.id())
                    .or_default()
                    .tags
                    .push(format!("tag: {tag}"));
            }
        } else if let Some(remote) = name.strip_prefix("refs/remotes/") {
            if r.kind() == Some(ReferenceType::Symbolic) {
                continue;
            }
            if let Ok(commit) = r.peel_to_commit() {
                map.entry(commit.id())
                    .or_default()
                    .remotes
                    .push(remote.to_string());
            }
        } else if name == "refs/stash"
            && let Ok(commit) = r.peel_to_commit()
        {
            map.entry(commit.id()).or_default().has_stash = true;
        }
    }
    Ok(map
        .into_iter()
        .map(|(oid, mut deco)| (oid, deco.format()))
        .collect())
}

fn field(out: &mut Vec<u8>, value: &[u8]) {
    out.extend_from_slice(value);
    out.push(0);
}

pub(crate) fn snapshot(dir: &Path) -> Result<Vec<u8>, git2::Error> {
    let repo = Repository::discover(dir)?;
    let mut out = Vec::new();
    let head = repo.head().ok();
    let symbolic = repo.find_reference("HEAD")?;
    let branch = head
        .as_ref()
        .filter(|h| h.is_branch())
        .map(|h| h.shorthand_bytes())
        .or_else(|| {
            symbolic
                .symbolic_target_bytes()
                .and_then(|s| s.strip_prefix(b"refs/heads/"))
        })
        .unwrap_or(b"(detached)");
    let oid = head.as_ref().and_then(|h| h.target());
    let upstream = if head.as_ref().is_some_and(|h| h.is_branch()) {
        head.as_ref()
            .and_then(|h| h.name().ok())
            .and_then(|name| name.strip_prefix("refs/heads/"))
            .and_then(|name| repo.find_branch(name, git2::BranchType::Local).ok())
            .and_then(|b| b.upstream().ok())
    } else {
        None
    };
    let divergence = oid
        .zip(upstream.as_ref().and_then(|b| b.get().target()))
        .and_then(|(a, b)| repo.graph_ahead_behind(a, b).ok())
        .map(|(a, b)| format!("+{a} -{b}"))
        .unwrap_or_default();
    for p in [
        repo.workdir().unwrap_or(repo.path()),
        repo.commondir(),
        repo.path(),
    ] {
        field(
            &mut out,
            p.canonicalize()
                .map_err(|e| git2::Error::from_str(&e.to_string()))?
                .as_os_str()
                .as_encoded_bytes(),
        );
    }
    field(&mut out, branch);
    field(
        &mut out,
        oid.map(|id| id.to_string()).unwrap_or_default().as_bytes(),
    );
    field(
        &mut out,
        upstream
            .as_ref()
            .map(Branch::get)
            .map(|r| r.shorthand_bytes())
            .unwrap_or_default(),
    );
    field(&mut out, divergence.as_bytes());
    field(&mut out, if repo.is_bare() { b"Bare" } else { b"Worktree" });
    field(&mut out, format!("{:?}", repo.state()).as_bytes());
    if !repo.is_bare() {
        let mut opts = StatusOptions::new();
        let show_untracked = repo
            .config()
            .ok()
            .and_then(|c| c.get_string("status.showUntrackedFiles").ok())
            .map(|s| s.trim().to_ascii_lowercase());
        match show_untracked.as_deref() {
            Some("no") => {
                opts.include_untracked(false);
            }
            Some("normal") => {
                opts.include_untracked(true).recurse_untracked_dirs(false);
            }
            _ => {
                opts.include_untracked(true).recurse_untracked_dirs(true);
            }
        }
        opts.renames_head_to_index(true)
            .renames_index_to_workdir(true);
        let index = repo.index()?;
        for entry in repo.statuses(Some(&mut opts))?.iter() {
            if entry.status().is_conflicted() {
                let path = std::ffi::CString::new(entry.path_bytes())
                    .map_err(|_| git2::Error::from_str("Invalid index path"))?;
                let path = super::filesystem_path(&path)?;
                let stages = [1, 2, 3].map(|stage| index.get_path(path, stage).is_some());
                let code: &[u8] = match stages {
                    [false, true, true] => b"AA",
                    [true, false, false] => b"DD",
                    [true, true, false] => b"UD",
                    [true, false, true] => b"DU",
                    [false, true, false] => b"AU",
                    [false, false, true] => b"UA",
                    _ => b"UU",
                };
                for value in [
                    b"Conflicts".as_slice(),
                    code,
                    entry.path_bytes(),
                    entry.path_bytes(),
                ] {
                    field(&mut out, value);
                }
                continue;
            }
            for (layer, delta) in [
                (b"Staged".as_slice(), entry.head_to_index()),
                (b"Unstaged", entry.index_to_workdir()),
            ] {
                let Some(d) = delta else { continue };
                let code: &[u8] = match d.status() {
                    Delta::Added => b"A",
                    Delta::Deleted => b"D",
                    Delta::Modified => b"M",
                    Delta::Renamed => b"R",
                    Delta::Copied => b"C",
                    Delta::Untracked => b"?",
                    Delta::Typechange => b"T",
                    _ => continue,
                };
                let old = d.old_file().path_bytes().unwrap_or(entry.path_bytes());
                let new = d.new_file().path_bytes().unwrap_or(old);
                for value in [
                    if code == b"?" { b"Untracked" } else { layer },
                    code,
                    old,
                    new,
                ] {
                    field(&mut out, value);
                }
            }
        }
    }
    if let Some(id) = oid {
        let mut walk = repo.revwalk()?;
        walk.set_sorting(git2::Sort::TIME)?;
        walk.push(id)?;
        for id in walk.take(5) {
            let commit = repo.find_commit(id?)?;
            for value in [
                b"Recent commits".as_slice(),
                b"*",
                commit.id().to_string().as_bytes(),
                commit.summary_bytes().unwrap_or_default(),
            ] {
                field(&mut out, value);
            }
        }
    }
    Ok(out)
}

pub(crate) fn read(
    dir: &Path,
    kind: &str,
    rev: &str,
    path: &Path,
    offset: usize,
) -> Result<Vec<u8>, git2::Error> {
    let repo = Repository::discover(dir)?;
    let mut out = vec![1]; // Success discriminator, including empty blobs.
    if kind == "blob" {
        let stage = match rev {
            ":index" | ":0" => Some(0),
            ":1" => Some(1),
            ":2" => Some(2),
            ":3" => Some(3),
            _ => None,
        };
        let id = if let Some(stage) = stage {
            repo.index()?
                .get_path(path, stage)
                .ok_or_else(|| git2::Error::from_str("Path absent from index"))?
                .id
        } else {
            repo.revparse_single(rev)?
                .peel_to_tree()?
                .get_path(path)?
                .id()
        };
        let blob = repo.find_blob(id)?;
        if blob.size() >= 64 * 1024 * 1024 {
            return Err(git2::Error::from_str("Blob exceeds the view limit"));
        }
        out.extend_from_slice(blob.content());
        return Ok(out);
    }
    if kind == "reflog" {
        let log = repo.reflog(rev)?;
        for entry in log.iter().rev() {
            let signature = entry.committer();
            for value in [
                entry.id_old().to_string().as_bytes(),
                entry.id_new().to_string().as_bytes(),
                signature.name_bytes(),
                signature.email_bytes(),
                signature.when().seconds().to_string().as_bytes(),
                signature.when().offset_minutes().to_string().as_bytes(),
                entry.message_bytes().unwrap_or_default(),
            ] {
                field(&mut out, value);
            }
        }
        return Ok(out);
    }
    let commit = repo.revparse_single(rev)?.peel_to_commit()?;
    match kind {
        "commit" => {
            field(&mut out, commit.id().to_string().as_bytes());
            field(&mut out, commit.author().name_bytes());
            field(&mut out, commit.author().email_bytes());
            field(
                &mut out,
                commit.author().when().seconds().to_string().as_bytes(),
            );
            field(
                &mut out,
                commit
                    .parent_ids()
                    .map(|p| p.to_string())
                    .collect::<Vec<_>>()
                    .join(" ")
                    .as_bytes(),
            );
            field(&mut out, commit.message_bytes());
        }
        "log" => {
            let mut walk = repo.revwalk()?;
            walk.set_sorting(git2::Sort::TIME | git2::Sort::TOPOLOGICAL)?;
            walk.push(commit.id())?;
            for id in walk.skip(offset).take(100) {
                let item = repo.find_commit(id?)?;
                field(&mut out, item.id().to_string().as_bytes());
                field(&mut out, item.author().name_bytes());
                field(&mut out, item.summary_bytes().unwrap_or_default());
            }
        }
        "log_rich" => {
            let limit = path
                .to_str()
                .and_then(|s| s.trim().parse::<usize>().ok())
                .filter(|&n| n > 0)
                .map(|n| n.min(1000))
                .unwrap_or(100);
            let decorations = collect_decorations(&repo)?;
            let mut walk = repo.revwalk()?;
            walk.set_sorting(git2::Sort::TIME | git2::Sort::TOPOLOGICAL)?;
            walk.push(commit.id())?;
            for id in walk.skip(offset).take(limit) {
                let oid = id?;
                let item = repo.find_commit(oid)?;
                let author = item.author();
                let when = author.when();
                let deco = decorations
                    .get(&oid)
                    .map(String::as_str)
                    .unwrap_or_default();
                field(&mut out, oid.to_string().as_bytes());
                field(&mut out, author.name_bytes());
                field(&mut out, when.seconds().to_string().as_bytes());
                field(&mut out, when.offset_minutes().to_string().as_bytes());
                field(&mut out, deco.as_bytes());
                field(&mut out, item.summary_bytes().unwrap_or_default());
            }
        }
        _ => return Err(git2::Error::from_str("Unknown Git read operation")),
    }
    Ok(out)
}
