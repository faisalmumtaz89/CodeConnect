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
    pub home: PathBuf,
    common: PathBuf,
    pub sandbox: PathBuf,
    pub tip: String,
    snapshot: Snapshot,
    branches: BTreeMap<String, String>,
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct Landing {
    pub path: PathBuf,
    pub branch: String,
    #[serde(default)]
    pub renamed_from: Option<String>,
    pub stash: bool,
}

#[derive(Serialize, Deserialize)]
struct Manifest {
    snapshot: Snapshot,
    refs: BTreeMap<String, String>,
    remotes: BTreeMap<String, String>,
    default: Option<String>,
    #[serde(default)]
    other_defaults: BTreeMap<String, String>,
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
    let branch = git(dir, &["symbolic-ref", "HEAD"])
        .context("Check out a branch before moving a detached HEAD.")?
        .strip_prefix("refs/heads/")
        .context("Check out a local branch before moving.")?
        .to_owned();
    let head = git(dir, &["rev-parse", "--verify", "HEAD"])
        .context("Make the first commit before moving this branch.")?;
    let changed = git(dir, &["diff", "--name-only", "--no-renames", "-z", "HEAD"])?;
    let staged = git(
        dir,
        &["diff", "--name-only", "--no-renames", "-z", "--cached"],
    )?;
    let new = git(dir, &["ls-files", "--others", "--exclude-standard", "-z"])?;
    // A folder git lists whole holds a checkout of its own nested here (a worktree): it is no part of this one.
    let (nested, new): (Vec<&str>, Vec<&str>) = new
        .split_terminator('\0')
        .partition(|path| path.ends_with('/'));
    let new: String = new.iter().map(|path| format!("{path}\0")).collect();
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
    let nested: Vec<String> = nested
        .iter()
        .map(|path| format!(":(exclude,literal,top){path}"))
        .collect();
    let mut add = vec!["add", "-A", "--", "."];
    add.extend(nested.iter().map(String::as_str));
    run(&add)?;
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
fn branches(dir: &Path) -> Result<BTreeMap<String, String>> {
    git(
        dir,
        &[
            "for-each-ref",
            "--format=%(refname) %(objectname)",
            "refs/heads/",
        ],
    )?
    .lines()
    .map(|line| {
        let (name, id) = line.split_once(' ').context("Unreadable branch")?;
        Ok((name.to_owned(), id.to_owned()))
    })
    .collect()
}

fn pack(dir: &Path, s: Snapshot, base: Option<&str>, dest: &Path) -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let repo = tmp.path();
    git(repo, &["init", "--bare"])?;
    alternate(repo, &common(dir)?.join("objects"))?;
    let mut refs = BTreeMap::new();
    refs.insert(format!("refs/heads/{}", s.branch), s.head.clone());
    let mut remotes = BTreeMap::new();
    let mut other_defaults = BTreeMap::new();
    let mut upstream = None;
    if base.is_some() {
        refs.extend(branches(dir)?);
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
        // Base discovery considers every remote HEAD, including a fork's upstream.
        for remote in remotes.keys() {
            let sym = format!("refs/remotes/{remote}/HEAD");
            if let Ok(target) = git(dir, &["symbolic-ref", &sym]) {
                other_defaults.insert(remote.clone(), target);
            }
        }
        upstream = git(dir, &["rev-parse", "--symbolic-full-name", "@{upstream}"]).ok();
        for name in other_defaults.values().chain(&upstream) {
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
        default: other_defaults.remove("origin"),
        other_defaults,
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
        branches: branches(home)?,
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
    for (remote, target) in &m.other_defaults {
        ensure!(
            m.remotes.contains_key(remote) && m.refs.contains_key(target),
            "Unknown remote default"
        );
        git(
            dir,
            &[
                "symbolic-ref",
                &format!("refs/remotes/{remote}/HEAD"),
                target,
            ],
        )?;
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

#[derive(Serialize, Deserialize)]
struct Plan {
    landing: Landing,
    // Full ref name -> (expected home tip, incoming tip). A zero tip creates a ref.
    updates: BTreeMap<String, (String, String)>,
}

const ABSENT: &str = "0000000000000000000000000000000000000000";

fn plan(b: &Baseline, m: &Manifest) -> Result<Plan> {
    let s = &m.snapshot;
    let current = branches(&b.common)?;
    let home: Vec<_> = current
        .keys()
        .filter_map(|name| name.strip_prefix("refs/heads/").map(str::to_owned))
        .collect();
    // A suffix must not take the name of a later incoming branch.
    let mut taken: Vec<_> = current
        .keys()
        .chain(m.refs.keys())
        .filter_map(|name| name.strip_prefix("refs/heads/").map(str::to_owned))
        .collect();
    let exists = b.home.exists();
    let changed = if exists {
        ensure!(
            common(&b.home)? == b.common,
            "The home repository has changed."
        );
        snapshot(&b.home, false)? != b.snapshot
    } else {
        current.get(&format!("refs/heads/{}", b.snapshot.branch)) != Some(&b.tip)
    };
    let mut updates = BTreeMap::new();
    let mut branch = s.branch.clone();
    let mut path = b.home.clone();
    for (name, tip) in &m.refs {
        let Some(short) = name.strip_prefix("refs/heads/") else {
            continue;
        };
        let primary = short == s.branch;
        if !primary && short == b.snapshot.branch && tip == &b.tip {
            continue;
        }
        let old = current.get(name);
        let diverged = old != b.branches.get(name)
            || old.is_some_and(|id| {
                id != tip && git(&b.common, &["merge-base", "--is-ancestor", id, tip]).is_err()
            });
        let separate = diverged || (changed && (primary || short == b.snapshot.branch));
        if separate {
            // A name home has no branch of comes back as it is; one it has takes the next free name.
            let mut free = if crate::starts::branch_taken(short, &home) {
                crate::starts::available_branch(short.to_owned(), &taken)
            } else {
                short.to_owned()
            };
            if primary {
                // The work comes back in a new worktree where Start makes one, named for its branch as Start's are:
                // a name whose folder is there already is taken too.
                let main = super::parse_worktrees(&git(
                    &b.common,
                    &["worktree", "list", "--porcelain", "-z"],
                )?)
                .into_iter()
                .next()
                .context("Git listed no checkout of the home repository")?
                .path;
                while crate::start_session::worktree_folder(&main, &free).exists() {
                    taken.push(free);
                    free = crate::starts::available_branch(short.to_owned(), &taken);
                }
                path = crate::start_session::worktree_folder(&main, &free);
                branch = free.clone();
            }
            taken.push(free.clone());
            updates.insert(format!("refs/heads/{free}"), (ABSENT.into(), tip.clone()));
        } else if old != Some(tip) {
            updates.insert(
                name.clone(),
                (old.cloned().unwrap_or_else(|| ABSENT.into()), tip.clone()),
            );
        }
    }
    let conflict = branch != s.branch;
    if exists && path == b.home {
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
            let added: BTreeSet<_> = added
                .split_terminator('\0')
                .map(str::to_lowercase)
                .collect();
            let ignored = git(
                &b.home,
                &["ls-files", "-oz", "--ignored", "--exclude-standard"],
            )?;
            for file in ignored.split_terminator('\0') {
                let folded = file.to_lowercase();
                let prefix = format!("{folded}/");
                let below = added
                    .range(prefix.clone()..)
                    .next()
                    .is_some_and(|p| p.starts_with(&prefix));
                ensure!(
                    !below
                        && !Path::new(&folded)
                            .ancestors()
                            .any(|p| added.contains(p.to_str().unwrap_or_default())),
                    "The return would overwrite the ignored file {file}."
                );
            }
        }
    }
    Ok(Plan {
        landing: Landing {
            path,
            renamed_from: conflict.then(|| s.branch.clone()),
            branch,
            stash: m.stash,
        },
        updates,
    })
}

// One Git transaction for all branches. A lock or ref-name conflict rejects
// the whole set before any checkout changes. Replays accept already applied tips.
fn update_branches(repo: &Path, plan: &Plan, undo: bool) -> Result<()> {
    let current = branches(repo)?;
    let mut commands = String::new();
    for (name, (old, new)) in &plan.updates {
        let (from, to) = if undo { (new, old) } else { (old, new) };
        if current.get(name).map_or(ABSENT, String::as_str) != to {
            commands.push_str(&format!("update {name} {to} {from}\n"));
        }
    }
    if !commands.is_empty() {
        let input = tempfile::NamedTempFile::new()?;
        fs::write(input.path(), commands)?;
        output(
            command(repo)?
                .args(["update-ref", "--stdin"])
                .stdin(input.reopen()?),
        )?;
    }
    Ok(())
}

fn apply(b: &Baseline, plan: &Plan, s: &Snapshot, made: &Path) -> Result<()> {
    let dir = &plan.landing.path;
    let created = !dir.exists();
    let name = format!("refs/heads/{}", plan.landing.branch);
    if created {
        git(
            &b.common,
            &[
                "worktree",
                "add",
                "--force",
                "--detach",
                "--no-checkout",
                path(dir)?,
                &s.head,
            ],
        )?;
        fs::write(made, "")?;
    }
    if created || dir != &b.home {
        let result = git(dir, &["symbolic-ref", "HEAD", &name]).and_then(|_| checkout(dir, s));
        if created && result.is_err() {
            // No longer this landing's before it goes: a cut in between leaves a worktree a later attempt passes by.
            fs::remove_file(made)?;
            git(&b.common, &["worktree", "remove", "--force", path(dir)?])?;
        }
        return result;
    }

    // Track old untracked files for deletions using a private index. The
    // user's real index stays intact until Git atomically writes it last.
    let scratch = tempfile::tempdir()?;
    let read = |args: &[&str]| {
        output(
            command(dir)?
                .env("GIT_INDEX_FILE", scratch.path().join("index"))
                .arg("read-tree")
                .args(args),
        )
    };
    read(&[&b.snapshot.work])?;
    let old_head = git(dir, &["symbolic-ref", "HEAD"])?;
    git(dir, &["symbolic-ref", "HEAD", &name])?;
    let result = read(&["-u", "--reset", &s.work]).and_then(|_| git(dir, &["read-tree", &s.index]));
    if let Err(error) = result {
        git(dir, &["symbolic-ref", "HEAD", &old_head])?;
        read(&[&s.work])?;
        read(&["-u", "--reset", &b.snapshot.work])?;
        return Err(error);
    }
    Ok(())
}

impl Baseline {
    /// Whether the repository the session left from is no longer there, so its code has nowhere to come home to.
    pub(crate) fn repository_gone(&self) -> bool {
        !self.common.join("objects").is_dir()
    }
}

/// Whether `dir` is the worktree this landing made (`made` is written once git has made it): still a checkout of its
/// own, where in any other folder git would work in the checkout around it.
fn made_here(dir: &Path, made: &Path) -> bool {
    made.exists()
        && git(dir, &["rev-parse", "--show-toplevel"])
            .is_ok_and(|top| dir.canonicalize().is_ok_and(|dir| dir == Path::new(&top)))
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
    // same operation after a cut must never allocate another worktree, unless
    // its path holds one this landing did not make: then what the plan moved
    // goes back and the work takes the next free name.
    let journal = src.join("landing");
    let made = src.join("made");
    let kept: Option<Plan> = if journal.exists() {
        Some(serde_json::from_slice(&fs::read(&journal)?)?)
    } else {
        None
    };
    let kept = match kept {
        Some(kept)
            if kept.landing.path != b.home
                && kept.landing.path.exists()
                && !made_here(&kept.landing.path, &made) =>
        {
            update_branches(&b.common, &kept, true)?;
            None
        }
        kept => kept,
    };
    let target = match kept {
        Some(target) => target,
        None => {
            let target = plan(b, &m)?;
            fs::write(src.join("pending"), serde_json::to_vec(&target)?)?;
            fs::rename(src.join("pending"), journal)?;
            target
        }
    };
    update_branches(&b.common, &target, false)?;
    if let Err(error) = apply(b, &target, &m.snapshot, &made) {
        update_branches(&b.common, &target, true).context("Could not restore home branches")?;
        return Err(error);
    }
    Ok(target.landing)
}

/// A PR carries only the checked-out history. Neither the index nor dirty files travel.
pub(crate) fn pr_bundle(dir: &Path, known: &str, head: &str, dest: &Path) -> Result<()> {
    ensure!(
        git(dir, &["rev-parse", "HEAD"])? == head,
        "The sandbox branch moved"
    );
    git(
        dir,
        &[
            "bundle",
            "create",
            path(dest)?,
            "HEAD",
            &format!("^{known}"),
        ],
    )?;
    Ok(())
}

pub(crate) fn pr_tip(dir: &Path, reference: &str) -> Option<String> {
    git(dir, &["rev-parse", "--verify", reference]).ok()
}

pub(crate) fn import_pr(
    dir: &Path,
    bundle: Option<&Path>,
    head: &str,
    reference: &str,
) -> Result<()> {
    ensure!(
        matches!(head.len(), 40 | 64) && head.bytes().all(|c| c.is_ascii_hexdigit()),
        "Invalid sandbox commit"
    );
    if let Some(file) = bundle {
        let listed = git(dir, &["bundle", "unbundle", path(file)?])?;
        ensure!(listed == format!("{head} HEAD"), "The sandbox branch moved");
    }
    ensure!(
        git(dir, &["cat-file", "-t", head])? == "commit",
        "Expected a commit"
    );
    git(dir, &["update-ref", reference, head])?;
    Ok(())
}

/// Read attributes at each commit, including files edited and then removed again. Each commit's tree is read into a
/// scratch index and its attributes asked of that index (`check-attr --cached`), which every git supports, where
/// `check-attr --source` needs git 2.40.
pub(crate) fn proposal(dir: &Path, base: &str, source: &str) -> Result<(String, String)> {
    let range = format!("{base}..{source}");
    let commits = git(dir, &["rev-list", "--reverse", &range, "--"])?;
    ensure!(!commits.is_empty(), "No commits to propose");
    let scratch = tempfile::tempdir()?;
    let index = scratch.path().join("index");
    let names = scratch.path().join("paths");
    for oid in commits.lines() {
        let paths = git(
            dir,
            &[
                "diff-tree",
                "--root",
                "-m",
                "--no-commit-id",
                "--no-renames",
                "--diff-filter=AMT",
                "--name-only",
                "-r",
                "-z",
                oid,
            ],
        )?;
        output(
            command(dir)?
                .env("GIT_INDEX_FILE", &index)
                .args(["read-tree", oid]),
        )?;
        fs::write(&names, paths)?;
        let attrs = output(
            command(dir)?
                .env("GIT_INDEX_FILE", &index)
                .stdin(fs::File::open(&names)?)
                .args(["check-attr", "--cached", "-z", "--stdin", "filter"]),
        )?;
        let mut fields = attrs.split_terminator('\0');
        while let (Some(name), Some(_), Some(filter)) =
            (fields.next(), fields.next(), fields.next())
        {
            ensure!(filter != "lfs", "Git LFS file: {name}");
        }
    }
    let title = git(dir, &["show", "-s", "--format=%s", source, "--"])?;
    let body = if commits.lines().count() == 1 {
        git(dir, &["show", "-s", "--format=%b", source, "--"])?
    } else {
        git(dir, &["log", "--reverse", "--format=* %s", &range, "--"])?
    };
    Ok((title, body.trim_end().to_owned()))
}
