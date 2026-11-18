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
    let upstream = repo
        .find_branch(
            std::str::from_utf8(branch).unwrap_or(""),
            git2::BranchType::Local,
        )
        .and_then(|b| b.upstream())
        .ok();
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
        for entry in repo.statuses(Some(&mut opts))?.iter() {
            if entry.status().is_conflicted() {
                for value in [
                    b"Conflicts".as_slice(),
                    b"U",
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
