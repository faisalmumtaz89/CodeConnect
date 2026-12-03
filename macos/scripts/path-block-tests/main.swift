import Foundation

var failures = 0
let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: root) }

func check(_ condition: Bool, _ what: String) {
    if !condition {
        failures += 1
        print("FAIL: \(what)")
    }
}

func scratchHome() throws -> URL {
    let home = root.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return home
}

func blocks(in data: Data) -> Int {
    String(decoding: data, as: UTF8.self).components(separatedBy: "# Added by CodeConnect: its command line tools.").count - 1
}

func inode(_ url: URL) throws -> Int {
    try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as! Int
}

func permissions(_ url: URL) throws -> Int {
    try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! Int
}

let added = Data("\n# Added by CodeConnect: its command line tools.\nexport PATH=\"$HOME/.codeconnect/bin:$PATH\"\n".utf8)

let appendable: [(String, Data)] = [
    ("UTF-8", Data("# café\nexport EDITOR=vim".utf8)),
    ("Latin-1", "# café\nexport EDITOR=vim\n".data(using: .isoLatin1)!),
]
for (name, original) in appendable {
    let home = try scratchHome()
    let bin = home.appendingPathComponent(".codeconnect/bin")
    let profile = PathBlock.file(home: home)
    try original.write(to: profile)
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: profile.path)
    let before = try inode(profile)
    try PathBlock.add(home: home, bin: bin)
    let once = try Data(contentsOf: profile)
    check(once == original + added, "\(name): the block is appended after the original bytes")
    check(try inode(profile) == before, "\(name): the profile is the same file")
    check(try permissions(profile) == 0o640, "\(name): the profile keeps its permissions")
    try PathBlock.add(home: home, bin: bin)
    check(try Data(contentsOf: profile) == once, "\(name): a second add changes nothing")
}

let refused: [(String, Data)] = [
    ("UTF-16", "# café\nexport EDITOR=vim\n".data(using: .utf16)!),
    ("UTF-16 without a BOM", "export EDITOR=vim\n".data(using: .utf16LittleEndian)!),
]
for (name, original) in refused {
    let home = try scratchHome()
    let profile = PathBlock.file(home: home)
    try original.write(to: profile)
    check((try? PathBlock.add(home: home, bin: home.appendingPathComponent(".codeconnect/bin"))) == nil,
          "\(name): the profile is refused")
    check(try Data(contentsOf: profile) == original, "\(name): the profile is unchanged")
}

do {
    let home = try scratchHome()
    let profile = PathBlock.file(home: home)
    let original = Data("export EDITOR=vim\n".utf8) + added
    try original.write(to: profile)
    try PathBlock.add(home: home, bin: home.appendingPathComponent(".codeconnect/bin"))
    check(try Data(contentsOf: profile) == original, "Already added: the profile is unchanged")
}

do {
    let home = try scratchHome()
    let profile = PathBlock.file(home: home)
    let original = Data("export EDITOR=vim\n".utf8) + added + Data("export PATH=/usr/bin:/bin\n".utf8)
    try original.write(to: profile)
    try PathBlock.add(home: home, bin: home.appendingPathComponent(".codeconnect/bin"))
    check(try Data(contentsOf: profile) == original + added, "Added before a later PATH: the block is added again at the end")
}

signal(SIGXFSZ, SIG_IGN)
for (name, original) in [("Write fails part way", Data("export EDITOR=vim\n".utf8)), ("Missing, write fails part way", nil)] {
    let home = try scratchHome()
    let bin = home.appendingPathComponent(".codeconnect/bin")
    let profile = PathBlock.file(home: home)
    try original?.write(to: profile)
    var limit = rlimit()
    getrlimit(RLIMIT_FSIZE, &limit)
    var tight = limit
    tight.rlim_cur = rlim_t((original?.count ?? 0) + 20)
    setrlimit(RLIMIT_FSIZE, &tight)
    let failed = (try? PathBlock.add(home: home, bin: bin)) == nil
    setrlimit(RLIMIT_FSIZE, &limit)
    check(failed, "\(name): the add fails")
    check((try? Data(contentsOf: profile)) ?? Data() == original ?? Data(), "\(name): the profile is as it was")
    try PathBlock.add(home: home, bin: bin)
    check(try Data(contentsOf: profile) == (original ?? Data()) + added, "\(name): a retry adds the whole block")
}

do {
    let home = try scratchHome()
    let bin = home.appendingPathComponent(".codeconnect/bin")
    let profile = PathBlock.file(home: home)
    let target = home.appendingPathComponent("dotfiles-zprofile")
    try Data("export EDITOR=vim\n".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: target)
    try PathBlock.add(home: home, bin: bin)
    check((try? FileManager.default.destinationOfSymbolicLink(atPath: profile.path)) == target.path,
          "Symlink: the profile stays a link")
    check(blocks(in: try Data(contentsOf: target)) == 1, "Symlink: the block is added to the file it links to")
}

do {
    let home = try scratchHome()
    let profile = PathBlock.file(home: home)
    let target = home.appendingPathComponent("dotfiles-zprofile")
    try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: target)
    check((try? PathBlock.add(home: home, bin: home.appendingPathComponent(".codeconnect/bin"))) == nil,
          "Dangling symlink: the profile is refused")
    check(!FileManager.default.fileExists(atPath: target.path), "Dangling symlink: nothing is created")
}

do {
    let home = try scratchHome()
    let bin = home.appendingPathComponent(".codeconnect/bin")
    try PathBlock.add(home: home, bin: bin)
    try PathBlock.add(home: home, bin: bin)
    check(try Data(contentsOf: PathBlock.file(home: home)) == added, "Missing: the profile is created with one block")
}

print(failures == 0 ? "PathBlock: all passed" : "PathBlock: \(failures) failed")
exit(failures == 0 ? 0 : 1)
