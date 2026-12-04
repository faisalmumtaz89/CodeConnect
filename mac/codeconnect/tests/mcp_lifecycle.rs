use std::io::{BufRead, BufReader, ErrorKind, Write};
use std::net::Shutdown;
use std::os::fd::OwnedFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

const LIMIT: Duration = Duration::from_secs(5);

fn read(reader: &mut impl BufRead) -> Value {
    let mut line = String::new();
    reader.read_line(&mut line).expect("timely reply");
    serde_json::from_str(&line).expect("one JSON reply")
}

#[test]
fn a_pending_start_belongs_to_its_stdio_request() {
    let home =
        std::path::Path::new("/tmp").join(format!("cc-mcp-{}", protocol::uid::new().unwrap()));
    std::fs::create_dir(&home).unwrap();
    let socket = home.join("ccd.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    listener.set_nonblocking(true).unwrap();
    let (wire, stdio) = UnixStream::pair().unwrap();
    wire.set_read_timeout(Some(LIMIT)).unwrap();
    let mut replies = BufReader::new(wire.try_clone().unwrap());
    let mut mcp = Command::new(env!("CARGO_BIN_EXE_codeconnect"))
        .args(["mcp", "--starts", "--socket"])
        .arg(socket)
        .env("HOME", &home)
        .env("CODECONNECT_HOME", &home)
        .env(protocol::ENV_SESSION_UID, "parent")
        .stdin(Stdio::from(OwnedFd::from(stdio.try_clone().unwrap())))
        .stdout(Stdio::from(OwnedFd::from(stdio)))
        .spawn()
        .unwrap();
    let send = |message: Value| writeln!(&wire, "{message}").unwrap();
    let start = |id: Value| {
        send(json!({
            "jsonrpc": "2.0", "id": id, "method": "tools/call",
            "params": {"name": "sessions_start", "arguments": {
                "sessions": [{"title": "Review", "brief": "Check the fixture."}]
            }}
        }))
    };
    let cancel = |id: Value| {
        send(json!({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":id}}))
    };
    let ping = |id| send(json!({"jsonrpc":"2.0","id":id,"method":"ping"}));
    let mail = |id| {
        send(json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":"msg_read"}}))
    };
    let opened = |kind| {
        let deadline = Instant::now() + LIMIT;
        let stream = loop {
            match listener.accept() {
                Ok((stream, _)) => break stream,
                Err(err) if err.kind() == ErrorKind::WouldBlock && Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(5))
                }
                Err(err) => panic!("expected {kind} connection: {err}"),
            }
        };
        stream.set_nonblocking(false).unwrap();
        stream.set_read_timeout(Some(LIMIT)).unwrap();
        let mut stream = BufReader::new(stream);
        let frame = read(&mut stream);
        assert_eq!(frame["type"], kind);
        assert_eq!(frame["from_uid"], "parent");
        stream
    };

    start(json!("7"));
    let mut first = opened("start_sessions");
    cancel(json!(7));
    mail(11);
    cancel(json!(11));
    ping(1);
    assert_eq!(
        read(&mut replies),
        json!({"jsonrpc":"2.0","id":1,"result":{}})
    );
    start(json!("busy"));
    let busy = read(&mut replies);
    assert_eq!(busy["id"], "busy");
    assert_eq!(busy["result"]["isError"], true);
    send(json!({"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"unknown"}}));
    let unknown = read(&mut replies);
    assert_eq!(unknown["id"], 10);
    assert_eq!(
        unknown["result"]["content"][0]["text"],
        "no such tool: unknown"
    );
    writeln!(
        first.get_mut(),
        "{}",
        json!({"type":"sessions_started","text":"Reviewed.","refused":false})
    )
    .unwrap();
    let answer = read(&mut replies);
    assert_eq!(answer["id"], "7");
    assert_eq!(answer["result"]["content"][0]["text"], "Reviewed.");
    assert_eq!(answer["result"]["isError"], false);

    start(json!(8));
    let mut second = opened("start_sessions");
    mail(12);
    mail(13);
    let overflow = read(&mut replies);
    assert_eq!(overflow["id"], 13);
    assert_eq!(overflow["result"]["isError"], true);
    cancel(json!(8));
    assert_eq!(second.read_line(&mut String::new()).unwrap(), 0);
    let mut batch = opened("read_agent_messages");
    writeln!(batch.get_mut(), "{}", json!({"type":"agent_messages","offer":"batch","messages":[],"updates":[],"more_pending":false})).unwrap();
    let delivered = read(&mut replies);
    assert_eq!(delivered["id"], 12);
    assert_eq!(delivered["result"]["isError"], false);
    assert_eq!(
        read(&mut batch),
        json!({"type":"mail_read","offer":"batch"})
    );
    writeln!(batch.get_mut(), "{}", json!({"type":"ack"})).unwrap();
    ping(2);
    assert_eq!(
        read(&mut replies),
        json!({"jsonrpc":"2.0","id":2,"result":{}})
    );

    start(json!("last"));
    let mut last = opened("start_sessions");
    mail(14);
    wire.shutdown(Shutdown::Write).unwrap();
    assert_eq!(last.read_line(&mut String::new()).unwrap(), 0);
    assert_eq!(replies.read_line(&mut String::new()).unwrap(), 0);
    assert!(mcp.wait().unwrap().success());
    assert_eq!(listener.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
    std::fs::remove_dir_all(home).unwrap();
}
