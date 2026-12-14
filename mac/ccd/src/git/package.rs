//! Git is the authority for both trees. Temporary refs live in a private repository,
//! never in the user's branches or stash. Empty directories have no Git representation.
use anyhow::{ensure, Context, Result};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

#[derive(Clone, Serialize, Deserialize, PartialEq)]
struct Snapshot {
    branch: String,
    head: String,
    index: String,
    work: String,
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct Baseline {
    home: PathBuf,
    common: PathBuf,
    pub sandbox: PathBuf,
    pub tip: String,
    snapshot: Snapshot,
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct Landing {
    pub path: PathBuf,
    pub branch: String,
    pub stash: bool,
}

#[derive(Serialize, Deserialize)]
struct Manifest {
    snapshot: Snapshot,
    refs: BTreeMap<String, String>,
    remotes: BTreeMap<String, String>,
    default: Option<String>,
    upstream: Option<String>,
    name: Option<String>,
    email: Option<String>,
    stash: bool,
}

fn path(p: &Path) -> Result<&str> {
    p.to_str().context("Git cannot transfer this path")
}
fn command(dir: &Path) -> Result<Command> {
    let mut c = Command::new(super::git_bin(None).context("Git is not installed")?);
    c.current_dir(dir)
        .stdin(Stdio::null())
        .stderr(Stdio::piped())
        .args(["-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0"]);
    Ok(c)
}
fn output(c: &mut Command) -> Result<String> {
    let out = crate::spawn::output_std(c)?;
    ensure!(
        out.status.success(),
        "Git: {}",
        String::from_utf8_lossy(&out.stderr).trim()
    );
    let s = String::from_utf8(out.stdout).context("Git cannot transfer a non-UTF-8 path")?;
    Ok(s.strip_suffix('\n').unwrap_or(&s).to_owned())
}
fn git(dir: &Path, args: &[&str]) -> Result<String> {
    output(command(dir)?.args(args))
}
fn common(dir: &Path) -> Result<PathBuf> {
    Ok(git(
        dir,
        &["rev-parse", "--path-format=absolute", "--git-common-dir"],
    )?
    .into())
}

fn snapshot(dir: &Path, insensitive: bool) -> Result<Snapshot> {
    let admin = PathBuf::from(git(dir, &["rev-parse", "--absolute-git-dir"])?);
    for (marker, op) in [
        ("MERGE_HEAD", "merge"),
        ("rebase-merge", "rebase"),
        ("rebase-apply", "rebase"),
        ("CHERRY_PICK_HEAD", "cherry-pick"),
        ("sequencer", "cherry-pick"),
    ] {
        ensure!(
            !admin.join(marker).exists(),
            "Finish the {op} before moving this session."
        );
    }
    let branch = git(dir, &["symbolic-ref", "--short", "HEAD"])
        .context("Check out a branch before moving a detached HEAD.")?;
    let head = git(dir, &["rev-parse", "--verify", "HEAD"])
        .context("Make the first commit before moving this branch.")?;
    let changed = git(dir, &["diff", "--name-only", "--no-renames", "-z", "HEAD"])?;
    let staged = git(
        dir,
        &["diff", "--name-only", "--no-renames", "-z", "--cached"],
    )?;
    let new = git(dir, &["ls-files", "--others", "--exclude-standard", "-z"])?;
    let scratch = tempfile::tempdir()?;
    // One attribute lookup even for a checkout with thousands of new paths.
    let paths = scratch.path().join("paths");
    fs::write(&paths, [changed, staged, new].concat())?;
    let attrs = output(command(dir)?.stdin(fs::File::open(paths)?).args([
        "check-attr",
        "-z",
        "--stdin",
        "filter",
    ]))?;
    let mut fields = attrs.split_terminator('\0');
    while let (Some(file), Some(_), Some(filter)) = (fields.next(), fields.next(), fields.next()) {
        ensure!(
            filter != "lfs",
            "Git LFS has a local edit at {file}. Undo or commit it before moving."
        );
    }
    let index = git(dir, &["write-tree"])?;
    let run = |args: &[&str]| {
        output(
            command(dir)?
                .env("GIT_INDEX_FILE", scratch.path().join("index"))
                .args(args),
        )
    };
    run(&["read-tree", &index])?;
    run(&["add", "-A", "--", "."])?;
    let work = run(&["write-tree"])?;
    for tree in [&index, &work] {
        let mut seen = HashMap::new();
        for entry in git(dir, &["ls-tree", "-r", "-z", "--name-only", tree])?.split_terminator('\0')
        {
            ensure!(
                entry.len() < 4096 && entry.split('/').all(|s| s.len() <= 255),
                "The sandbox cannot create {entry}."
            );
            if insensitive {
                for p in Path::new(entry).ancestors() {
                    if let Some(other) = seen.insert(path(p)?.to_lowercase(), p) {
                        ensure!(
                            p == other,
                            "{} and {} differ only by case.",
                            other.display(),
                            p.display()
                        );
                    }
                }
            }
        }
    }
    Ok(Snapshot {
        branch,
        head,
        index,
        work,
    })
}

fn clean_url(s: &str) -> String {
    let Some((scheme, rest)) = s.split_once("://") else {
        return s.to_owned();
    };
    let rest = rest.split(['?', '#']).next().unwrap_or_default();
    let end = rest.find('/').unwrap_or(rest.len());
    let host = rest[..end].rsplit('@').next().unwrap_or_default();
    format!("{scheme}://{host}{}", &rest[end..])
}

fn alternate(dir: &Path, objects: &Path) -> Result<()> {
    fs::write(
        dir.join("objects/info/alternates"),
        format!("{}\n", path(objects)?),
    )?;
    Ok(())
}
fn pack(dir: &Path, s: Snapshot, base: Option<&str>, dest: &Path) -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let repo = tmp.path();
    git(repo, &["init", "--bare"])?;
    alternate(repo, &common(dir)?.join("objects"))?;
    let mut refs = BTreeMap::new();
    refs.insert(format!("refs/heads/{}", s.branch), s.head.clone());
    let mut remotes = BTreeMap::new();
    let mut default = None;
    let mut upstream = None;
    if base.is_some() {
        for row in git(
            dir,
            &[
                "for-each-ref",
                "--format=%(refname) %(objectname)",
                "refs/heads/",
            ],
        )?
        .lines()
        {
            let (name, id) = row.split_once(' ').context("Unreadable branch")?;
            refs.insert(name.to_owned(), id.to_owned());
        }
    } else {
        for name in git(dir, &["remote"])?.lines() {
            remotes.insert(
                name.to_owned(),
                clean_url(&git(
                    dir,
                    &["config", "--get", &format!("remote.{name}.url")],
                )?),
            );
        }
        default = git(dir, &["symbolic-ref", "refs/remotes/origin/HEAD"]).ok();
        upstream = git(dir, &["rev-parse", "--symbolic-full-name", "@{upstream}"]).ok();
        for name in default.iter().chain(&upstream) {
            refs.insert(name.clone(), git(dir, &["rev-parse", "--verify", name])?);
        }
    }
    for (name, id) in &refs {
        git(repo, &["update-ref", name, id])?;
    }
    for (label, tree) in [("index", &s.index), ("work", &s.work)] {
        let id = output(
            command(repo)?
                .env("GIT_AUTHOR_DATE", "1000000000 +0000")
                .env("GIT_COMMITTER_DATE", "1000000000 +0000")
                .args([
                    "-c",
                    "user.name=CodeConnect",
                    "-c",
                    "user.email=transfer@example.invalid",
                    "commit-tree",
                    tree,
                    "-p",
                    &s.head,
                    "-m",
                    label,
                ]),
        )?;
        git(
            repo,
            &["update-ref", &format!("refs/transfer/{label}"), &id],
        )?;
    }
    let m = Manifest {
        snapshot: s,
        refs,
        remotes,
        default,
        upstream,
        name: git(dir, &["config", "user.name"]).ok(),
        email: git(dir, &["config", "user.email"]).ok(),
        stash: git(dir, &["rev-parse", "--verify", "refs/stash"]).is_ok(),
    };
    fs::create_dir(dest)?;
    let mut c = command(repo)?;
    c.args(["bundle", "create"])
        .arg(dest.join("bundle"))
        .arg("--all");
    if let Some(tip) = base {
        c.arg(format!("^{tip}"));
    }
    output(&mut c)?;
    fs::write(dest.join("manifest"), serde_json::to_vec(&m)?)?;
    Ok(())
}

pub(crate) fn send(home: &Path, sandbox: &Path, dest: &Path) -> Result<Baseline> {
    ensure!(
        home.is_absolute() && sandbox.is_absolute(),
        "Both checkouts need absolute paths."
    );
    ensure!(
        git(home, &["rev-parse", "--show-prefix"])?.is_empty(),
        "Move the repository from its root."
    );
    let snapshot = snapshot(
        home,
        git(home, &["config", "--bool", "core.ignorecase"]).is_ok_and(|v| v == "true"),
    )?;
    let b = Baseline {
        home: home.into(),
        sandbox: sandbox.into(),
        common: common(home)?,
        tip: snapshot.head.clone(),
        snapshot: snapshot.clone(),
    };
    pack(home, snapshot, None, dest)?;
    Ok(b)
}
pub(crate) fn pack_return(dir: &Path, tip: &str, dest: &Path) -> Result<()> {
    pack(dir, snapshot(dir, true)?, Some(tip), dest)
}

fn manifest(src: &Path) -> Result<Manifest> {
    let m: Manifest = serde_json::from_slice(&fs::read(src.join("manifest"))?)?;
    let s = &m.snapshot;
    for id in m.refs.values().chain([&s.head, &s.index, &s.work]) {
        ensure!(
            id.len() == 40 && id.bytes().all(|v| v.is_ascii_hexdigit()),
            "Invalid transfer object"
        );
    }
    ensure!(
        m.refs.get(&format!("refs/heads/{}", s.branch)) == Some(&s.head),
        "Invalid branch tip"
    );
    Ok(m)
}
fn unpack(repo: &Path, src: &Path) -> Result<()> {
    git(
        repo,
        &[
            "-c",
            "transfer.fsckObjects=true",
            "bundle",
            "unbundle",
            path(&src.join("bundle"))?,
        ],
    )?;
    Ok(())
}
fn checkout(dir: &Path, s: &Snapshot) -> Result<()> {
    git(dir, &["read-tree", "-u", "--reset", &s.work])?;
    git(dir, &["read-tree", &s.index])?;
    Ok(())
}
fn stage(dir: &Path, src: &Path, m: &Manifest, base: Option<&Path>) -> Result<()> {
    git(dir, &["init"])?;
    if let Some(repo) = base {
        alternate(&dir.join(".git"), &repo.join("objects"))?;
    }
    unpack(dir, src)?;
    for (name, url) in &m.remotes {
        git(dir, &["remote", "add", "--", name, url])?;
    }
    for (name, id) in &m.refs {
        ensure!(
            name.starts_with("refs/heads/") || name.starts_with("refs/remotes/"),
            "Unexpected transfer ref"
        );
        git(dir, &["update-ref", name, id])?;
    }
    let s = &m.snapshot;
    git(
        dir,
        &["symbolic-ref", "HEAD", &format!("refs/heads/{}", s.branch)],
    )?;
    if let Some(name) = &m.default {
        git(dir, &["symbolic-ref", "refs/remotes/origin/HEAD", name])?;
    }
    if let Some(name) = &m.upstream {
        git(dir, &["branch", &format!("--set-upstream-to={name}")])?;
    }
    for (key, value) in [("user.name", &m.name), ("user.email", &m.email)] {
        if let Some(v) = value {
            git(dir, &["config", key, v])?;
        }
    }
    checkout(dir, s)?;
    ensure!(
        snapshot(dir, false)? == *s,
        "The transferred checkout does not match its source."
    );
    Ok(())
}

pub(crate) fn install(dir: &Path, src: &Path) -> Result<()> {
    let parent = dir.parent().context("Missing checkout parent")?;
    fs::create_dir_all(parent)?;
    let m = manifest(src)?;
    if dir.exists() {
        ensure!(
            snapshot(dir, false)? == m.snapshot,
            "The sandbox folder already exists."
        );
        return Ok(());
    }
    let tmp = tempfile::tempdir_in(parent)?;
    stage(tmp.path(), src, &m, None)?;
    fs::rename(tmp.path(), dir)?;
    Ok(())
}

fn plan(b: &Baseline, m: &Manifest) -> Result<Landing> {
    let s = &m.snapshot;
    let mut taken: Vec<String> = git(
        &b.common,
        &["for-each-ref", "--format=%(refname:strip=2)", "refs/heads/"],
    )?
    .lines()
    .map(str::to_owned)
    .collect();
    let exists = b.home.exists();
    let changed = if exists {
        ensure!(
            common(&b.home)? == b.common,
            "The home repository has changed."
        );
        snapshot(&b.home, false)? != b.snapshot
    } else {
        git(
            &b.common,
            &[
                "rev-parse",
                "--verify",
                &format!("refs/heads/{}", b.snapshot.branch),
            ],
        )
        .ok()
        .as_ref()
            != Some(&b.tip)
    };
    let conflict = changed || (s.branch != b.snapshot.branch && taken.contains(&s.branch));
    let branch = if conflict {
        taken.push(s.branch.clone());
        crate::starts::available_branch(s.branch.clone(), &taken)
    } else {
        s.branch.clone()
    };
    if exists && !conflict {
        // Ignored files are outside the baseline. A path added away must
        // not replace one of them or a directory containing one of them.
        let added = git(
            &b.home,
            &[
                "diff",
                "-z",
                "--no-renames",
                "--name-only",
                "--diff-filter=A",
                &b.snapshot.work,
                &s.work,
            ],
        )?;
        if !added.is_empty() {
            let added: BTreeSet<_> = added.split_terminator('\0').collect();
            let ignored = git(
                &b.home,
                &["ls-files", "-oz", "--ignored", "--exclude-standard"],
            )?;
            for file in ignored.split_terminator('\0') {
                let prefix = format!("{file}/");
                let below = added
                    .range(prefix.as_str()..)
                    .next()
                    .is_some_and(|p| p.starts_with(&prefix));
                ensure!(
                    !below
                        && !Path::new(file)
                            .ancestors()
                            .any(|p| added.contains(p.to_str().unwrap_or_default())),
                    "The return would overwrite the ignored file {file}."
                );
            }
        }
    }
    let path = if conflict {
        b.home
            .parent()
            .context("No worktree parent")?
            .join(format!("cc-{}", crate::secret::device_id()?))
    } else {
        b.home.clone()
    };
    Ok(Landing {
        path,
        branch,
        stash: m.stash,
    })
}

pub(crate) fn land(b: &Baseline, src: &Path) -> Result<Landing> {
    ensure!(
        b.common.join("objects").is_dir(),
        "The home repository is gone."
    );
    let m = manifest(src)?;
    let temp = tempfile::tempdir_in(&b.common)?;
    stage(temp.path(), src, &m, Some(&b.common))?;
    unpack(&b.common, src)?;
    // Keep the chosen destination next to the verified download. Replaying the
    // same operation after a cut must never allocate another worktree.
    let journal = src.join("landing");
    let target: Landing = if journal.exists() {
        serde_json::from_slice(&fs::read(&journal)?)?
    } else {
        let target = plan(b, &m)?;
        fs::write(src.join("pending"), serde_json::to_vec(&target)?)?;
        fs::rename(src.join("pending"), journal)?;
        target
    };
    let dir = &target.path;
    if !dir.exists() {
        git(
            &b.common,
            &[
                "worktree",
                "add",
                // The missing checkout can still be registered at this path.
                "--force",
                "--detach",
                "--no-checkout",
                path(dir)?,
                &m.snapshot.head,
            ],
        )?;
    } else if dir == &b.home {
        // Include the old untracked files so a deletion away also deletes them here.
        git(dir, &["read-tree", &b.snapshot.work])?;
    }
    let name = format!("refs/heads/{}", target.branch);
    git(dir, &["update-ref", &name, &m.snapshot.head])?;
    git(dir, &["symbolic-ref", "HEAD", &name])?;
    checkout(dir, &m.snapshot)?;
    for (name, id) in &m.refs {
        if let Some(branch) = name.strip_prefix("refs/heads/") {
            if branch != m.snapshot.branch
                && branch != b.snapshot.branch
                && git(dir, &["show-ref", "--verify", name]).is_err()
            {
                git(dir, &["update-ref", name, id, ""])?;
            }
        }
    }
    Ok(target)
}
