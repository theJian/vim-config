//! Byte-preserving records for the interactive Git status view.
use git2::{Branch, Delta, Repository, StatusOptions};
use std::path::Path;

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
        opts.include_untracked(true)
            .recurse_untracked_dirs(true)
            .renames_head_to_index(true)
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
        let id = if rev == ":index" {
            repo.index()?
                .get_path(path, 0)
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
            field(&mut out, commit.author().when().seconds().to_string().as_bytes());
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
        _ => return Err(git2::Error::from_str("Unknown Git read operation")),
    }
    Ok(out)
}
