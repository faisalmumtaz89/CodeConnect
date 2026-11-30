"""The agent host's notices: every crate linked into cc-agent-host, each with the licence texts it ships.

    notices.py <mac dir> > AGENT_HOST_NOTICES          runs `cargo metadata` for the four shipped targets
    notices.py <mac dir> <metadata.json>... > …        reads `cargo metadata` output given instead

A crate is listed when it is in cc-agent-host's resolved graph on any shipped target through normal dependencies;
a proc-macro crate and what only it depends on run in the compiler and are left out. The union of the targets'
graphs is listed, so the notices are the same bytes whichever target is built. Crates from this workspace carry the
repository's LICENSE; every other crate its `license_file`, else every file in its source whose name begins LICENSE,
LICENCE, COPYING, UNLICENSE or NOTICE, in any case. A crate with none is an error: nothing is written and the exit
status is 1.
"""
import json, os, re, subprocess, sys

TARGETS = ('aarch64-apple-darwin', 'x86_64-apple-darwin', 'x86_64-unknown-linux-musl', 'aarch64-unknown-linux-musl')
LICENCE_FILE = re.compile(r'^(licen[cs]e|copying|unlicense|notice)', re.IGNORECASE)


def metadata(mac, given):
    if given:
        return [json.load(open(path)) for path in given]
    run = lambda target: subprocess.run(
        ['cargo', 'metadata', '--locked', '--format-version', '1', '--filter-platform', target,
         '--manifest-path', os.path.join(mac, 'Cargo.toml')], capture_output=True, text=True, check=True).stdout
    return [json.loads(run(target)) for target in TARGETS]


def linked(meta):
    packages = {p['id']: p for p in meta['packages']}
    nodes = {n['id']: n for n in meta['resolve']['nodes']}
    stack, seen = [next(p['id'] for p in meta['packages'] if p['name'] == 'cc-agent-host')], {}
    while stack:
        pid = stack.pop()
        package = packages[pid]
        if pid in seen or any('proc-macro' in t['kind'] for t in package['targets']):
            continue
        seen[pid] = package
        stack += [d['pkg'] for d in nodes[pid]['deps'] if any(k['kind'] is None for k in d['dep_kinds'])]
    return seen.values()


def main():
    mac = os.path.abspath(sys.argv[1])
    crates = {}
    for meta in metadata(mac, sys.argv[2:]):
        for package in linked(meta):
            crates[(package['name'], package['version'])] = package
    workspace = sorted(f'{n} {v}' for (n, v), p in crates.items() if p['source'] is None)
    out = ["CodeConnect's agent host (cc-agent-host) is built from mac/cc-agent-host. It links the crates below,",
           'each listed with the licence texts it ships.', '',
           f'== CodeConnect ({", ".join(workspace)}): MIT', '', open(os.path.join(mac, '..', 'LICENSE')).read().rstrip('\n'), '']
    missing = []
    for (name, version), package in sorted(crates.items()):
        if package['source'] is None:
            continue
        folder = os.path.dirname(package['manifest_path'])
        files = ([package['license_file']] if package.get('license_file')
                 else sorted(f for f in os.listdir(folder) if LICENCE_FILE.match(f) and os.path.isfile(os.path.join(folder, f))))
        if not files:
            missing.append(f'{name} {version}')
            continue
        out += [f'== {name} {version}: {package.get("license") or "no licence expression"}', '']
        for f in files:
            out += [f'--- {f}', '', open(os.path.join(folder, f), encoding='utf-8').read().rstrip('\n'), '']
    if missing:
        sys.exit(f'notices.py: no licence file for {", ".join(missing)}')
    sys.stdout.write('\n'.join(out))


main()
