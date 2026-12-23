use serde_json::{json, Value};
use std::{fs, os::unix::fs::MetadataExt, path::Path, time::Duration};
use tokio::io::{duplex, split, AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream};
use tokio::time::{sleep, timeout};

type Client = BufReader<DuplexStream>;

fn connect(cwd: &Path) -> Client {
    let (client, server) = duplex(4096);
    let (input, output) = split(server);
    let cwd = cwd.to_owned();
    tokio::spawn(async move { super::serve(&cwd, "test", input, output).await.unwrap() });
    BufReader::new(client)
}

async fn send(c: &mut Client, message: Value) {
    let line = format!("{message}\n");
    c.write_all(line.as_bytes()).await.unwrap();
}

fn request(name: &str, args: Value) -> Value {
    json!({"jsonrpc":"2.0","id":"call","method":"tools/call","params":{"name":name,"arguments":args}})
}

async fn reply(c: &mut Client) -> Value {
    let mut line = String::new();
    let read = timeout(Duration::from_secs(5), c.read_line(&mut line));
    read.await.unwrap().unwrap();
    let msg: Value = serde_json::from_str(&line).unwrap();
    assert_eq!(msg["id"], "call");
    msg["result"].clone()
}

async fn call(c: &mut Client, name: &str, args: Value) -> Value {
    send(c, request(name, args)).await;
    reply(c).await
}

fn text(r: &Value) -> &str {
    r["content"][0]["text"].as_str().unwrap()
}

#[tokio::test]
async fn edits_keep_other_changes() {
    let dir = tempfile::tempdir().unwrap();
    let c = &mut connect(dir.path());
    let p = dir.path().join("file");
    let write = json!({"file_path":p, "content":"one\ntwo\ntwo\n"});
    let edit = json!({"file_path":p,"old_string":"one","new_string":"ONE"});
    let details = "codeconnect/details";
    let r = call(c, "Write", write.clone()).await;
    assert_eq!(r["_meta"][details]["type"], "create");
    let r = call(c, "Read", json!({"file_path":p,"offset":2,"limit":1})).await;
    assert_eq!(text(&r), "2\ttwo");
    let lines = json!({"numLines":1,"totalLines":3,"startLine":2});
    assert_eq!(r["_meta"][details]["file"], lines);
    let ambiguous = json!({"file_path":p,"old_string":"two","new_string":"2"});
    assert!(text(&call(c, "Edit", ambiguous).await).contains("2 matches"));
    let bg = json!({"command":"echo more >> file; echo done > ready; sleep 10","run_in_background":true});
    call(c, "Bash", bg).await;
    until(|| dir.path().join("ready").exists()).await;
    assert!(text(&call(c, "Write", write.clone()).await).contains("modified since read"));
    let before = fs::metadata(&p).unwrap().ino();
    let r = call(c, "Edit", edit.clone()).await;
    assert!(text(&r).contains("also holds changes"), "{}", text(&r));
    let hunk = json!({"oldStart":1,"oldLines":4,"newStart":1,"newLines":4,
        "lines":["-one","+ONE"," two"," two"," more"]});
    assert_eq!(r["_meta"][details]["structuredPatch"], json!([hunk]));
    assert_ne!(before, fs::metadata(&p).unwrap().ino());
    assert_eq!(fs::read_to_string(&p).unwrap(), "ONE\ntwo\ntwo\nmore\n");
    let r = call(c, "Write", write).await;
    assert_eq!(r["_meta"][details]["type"], "update", "{}", text(&r));
    call(c, "BashStop", json!({"id":"bash_1"})).await;
    fs::write(&p, "changed").unwrap();
    assert!(text(&call(c, "Edit", edit.clone()).await).contains("changed since"));
}

#[tokio::test]
async fn edit_during_foreground_bash() {
    let dir = tempfile::tempdir().unwrap();
    let c = &mut connect(dir.path());
    let p = dir.path().join("file");
    let write = json!({"file_path":p,"content":"one"});
    call(c, "Write", write.clone()).await;
    let mut slow = request("Bash", json!({"command":"touch ready; sleep 10"}));
    slow["id"] = json!("slow");
    send(c, slow).await;
    until(|| dir.path().join("ready").exists()).await;
    let edit = json!({"file_path":p,"old_string":"one","new_string":"two"});
    let r = call(c, "Edit", edit).await;
    assert_eq!(fs::read_to_string(&p).unwrap(), "two", "{}", text(&r));
    let r = call(c, "Write", write).await;
    assert_eq!(fs::read_to_string(&p).unwrap(), "one", "{}", text(&r));
}

#[tokio::test]
async fn cat_allows_edit_but_not_write() {
    let dir = tempfile::tempdir().unwrap();
    let c = &mut connect(dir.path());
    let p = dir.path().join("file");
    fs::write(&p, "before").unwrap();
    let cat = json!({"command":"cat file"});
    assert_eq!(text(&call(c, "Bash", cat).await), "before");
    let write = json!({"file_path":p,"content":"after"});
    assert!(text(&call(c, "Write", write).await).contains("Read it first"));
    let edit = json!({"file_path":p,"old_string":"before","new_string":"after"});
    let r = call(c, "Edit", edit).await;
    let path = p.display();
    assert_eq!(
        text(&r),
        format!("The file {path} has been updated successfully.")
    );
    assert_eq!(fs::read_to_string(p).unwrap(), "after");
}

#[tokio::test]
async fn server_lives_until_stream_close() {
    let dir = tempfile::tempdir().unwrap();
    let c = &mut connect(dir.path());
    fs::write(dir.path().join("index"), "served").unwrap();
    let detached = json!({"command":"sleep 10 3>&- 4<&- & disown; echo $!"});
    let r = call(c, "Bash", detached).await;
    let mut pids = vec![text(&r).trim().parse::<i32>().unwrap()];
    let mut replies = vec![];
    for (prefix, suffix) in [
        ("", "echo $!"),
        ("nohup ", "disown; echo $!"),
        ("(", "echo $!)"),
    ] {
        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        let server = format!("python3 -m http.server {port} --bind 127.0.0.1");
        let command = format!("{prefix}{server} & {suffix}");
        let r = call(c, "Bash", json!({"command":command})).await;
        pids.push(text(&r).trim().parse().unwrap());
        let get = format!("for i in {{1..40}}; do curl -fs --noproxy '*' http://127.0.0.1:{port}/index && exit 0; sleep .05; done; exit 1");
        let r = call(c, "Bash", json!({"command":get})).await;
        replies.push(text(&r).to_owned());
    }
    assert!(pids.iter().all(|&pid| unsafe { libc::kill(pid, 0) } == 0));
    c.shutdown().await.unwrap();
    until(|| pids.iter().all(|&pid| unsafe { libc::kill(pid, 0) } != 0)).await;
    assert_eq!(replies, ["served"; 3]);
}

#[tokio::test]
async fn reads_are_bounded() {
    let dir = tempfile::tempdir().unwrap();
    let c = &mut connect(dir.path());
    let p = dir.path().join("image");
    let read = json!({"file_path":p});
    for path in [dir.path(), &p] {
        let r = call(c, "Read", json!({"file_path":path})).await;
        assert_eq!(r["isError"], true);
    }
    fs::write(&p, b"\x89PNG\0").unwrap();
    let png = json!({"type":"image","mimeType":"image/png","data":"iVBORwA="});
    assert_eq!(call(c, "Read", read.clone()).await["content"][0], png);
    fs::write(&p, b"\xff").unwrap();
    assert_eq!(text(&call(c, "Read", read.clone()).await), "1\t�");
    fs::write(&p, b"a\0b").unwrap();
    assert!(text(&call(c, "Read", read.clone()).await).contains("binary"));
    fs::write(&p, vec![b'a'; 100001]).unwrap();
    assert!(text(&call(c, "Read", read.clone()).await).contains("Use offset and limit"));
    let mut f = fs::File::create(&p).unwrap();
    std::io::Write::write_all(&mut f, b"\x89PNG").unwrap();
    f.set_len(9 << 20).unwrap();
    let r = call(c, "Read", read).await;
    assert_eq!(r["isError"], true, "unbounded image");
}

async fn until(done: impl Fn() -> bool) {
    timeout(Duration::from_secs(3), async {
        while !done() {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap()
}

#[tokio::test]
async fn bash_reaps_groups() {
    let dir = tempfile::tempdir().unwrap();
    let c = &mut connect(dir.path());
    let r = call(c, "Bash", json!({"command":"printf %040000d 1"})).await;
    assert_eq!(text(&r).len(), 30000);
    let r = call(c, "BashStop", json!({"id":"absent"})).await;
    assert_eq!(r["isError"], true);
    for end in ["timeout", "cancel", "stop", "close"] {
        let bg = matches!(end, "stop" | "close");
        let cmd = format!("set -m; trap '' TERM; sleep 10 & echo $! > {end}; wait");
        let args = json!({"command":cmd,"run_in_background":bg,"timeout":if end=="timeout"{500}else{120000}});
        send(c, request("Bash", args)).await;
        let path = dir.path().join(end);
        until(|| fs::metadata(&path).is_ok_and(|m| m.len() > 0)).await;
        let pid = fs::read_to_string(path).unwrap();
        let pid = pid.trim().parse::<i32>().unwrap();
        if bg {
            assert!(text(&reply(c).await).contains("bash_"));
        }
        match end {
            "cancel" => {
                let cancel =
                    json!({"method":"notifications/cancelled","params":{"requestId":"call"}});
                send(c, cancel).await;
                assert_eq!(reply(c).await["isError"], true);
            }
            "stop" => {
                let r = call(c, "BashStop", json!({"id":"bash_1"})).await;
                assert_eq!(text(&r), "stopped");
            }
            "timeout" => assert!(text(&reply(c).await).contains("timed out")),
            "close" => c.shutdown().await.unwrap(),
            _ => unreachable!(),
        }
        until(|| unsafe { libc::kill(pid, 0) } != 0).await;
    }
}

#[tokio::test]
async fn everyday_calls_go_on_working() {
    let dir = tempfile::tempdir().unwrap();
    let mut c = connect(dir.path());
    let c = &mut c;
    let p = dir.path().join("f.txt");
    let bash = |command: &str| json!({ "command": command });

    // A file deleted after it was read is written again.
    fs::write(&p, "one\n").unwrap();
    call(c, "Read", json!({"file_path":p})).await;
    fs::remove_file(&p).unwrap();
    let r = call(c, "Write", json!({"file_path":p,"content":"two\n"})).await;
    assert!(r["isError"].is_null(), "{r}");

    // Windows line endings: Read shows none, so an edit names none, and the file keeps them.
    fs::write(&p, "a\r\nb\r\nc").unwrap();
    let edit = json!({"file_path":p,"old_string":"a\nb","new_string":"x\ny"});
    let r = call(c, "Edit", edit).await;
    assert!(r["isError"].is_null(), "{r}");
    assert_eq!(fs::read(&p).unwrap(), b"x\r\ny\r\nc");

    // The folder a command moved to stays, also when it exits early or another call ends later.
    fs::create_dir(dir.path().join("sub")).unwrap();
    send(c, request("Bash", bash("sleep 0.3"))).await;
    send(c, request("Bash", bash("cd sub; exit 0"))).await;
    reply(c).await;
    reply(c).await;
    assert!(text(&call(c, "Bash", bash("pwd")).await).ends_with("/sub\n"));

    // A folder that is gone puts the next command back at the project.
    call(c, "Bash", bash("rm -rf ../sub")).await;
    let r = call(c, "Bash", bash("ls")).await;
    assert_eq!(text(&r), "f.txt\n", "{r}");

    // Git asks for no editor.
    let r = call(c, "Bash", bash("printf %s \"$GIT_EDITOR\"")).await;
    assert_eq!(text(&r), "true");

    // A background command has no time limit, and its file holds everything it said.
    let args = json!({"command":"head -c 9000000 /dev/zero; sleep 0.5; echo late",
        "run_in_background":true,"timeout":100});
    let r = call(c, "Bash", args).await;
    let log = text(&r).rsplit(' ').next().unwrap().to_owned();
    until(|| fs::read(&log).is_ok_and(|b| b.ends_with(b"late\n"))).await;
}
