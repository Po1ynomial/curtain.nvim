mod protocol;
mod session;
mod worker;

use std::env;
use std::io::{self, BufRead, Write};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use std::sync::mpsc::{self, SyncSender};
use std::thread;

use curtain_service::asset::Store;
use protocol::{Command, Event, Key, Request, Stamp, VERSION, send};
use session::Session;
use worker::{Job, Output, Task};

const WORKERS: usize = 2;

enum Input {
    Request(Request),
    Invalid(Option<u64>, String),
    Eof(io::Result<()>),
    Finished {
        lane: usize,
        stamp: Stamp,
        key: Option<Key>,
        result: io::Result<Output>,
    },
}

fn read_requests(tx: &SyncSender<Input>) -> io::Result<()> {
    for line in io::stdin().lock().split(b'\n') {
        let line = line?;
        let message = match serde_json::from_slice::<Request>(&line) {
            Ok(mut request) => {
                // Match a newly opened alias to previous disk reads without
                // filesystem I/O on the coordinator or on each edit.
                if let Command::Open {
                    path: Some(path),
                    resolved,
                    ..
                } = &mut request.command
                {
                    *resolved = path.canonicalize().ok();
                }
                Input::Request(request)
            }
            Err(e) => {
                let id = serde_json::from_slice::<serde_json::Value>(&line)
                    .ok()
                    .and_then(|v| v.get("id")?.as_u64());
                Input::Invalid(id, e.to_string())
            }
        };
        if tx.send(message).is_err() {
            break;
        }
    }
    Ok(())
}

fn worker(lane: usize, store: Store, tx: SyncSender<Input>) -> io::Result<mpsc::Sender<Job>> {
    let (jobs, rx) = mpsc::channel::<Job>();
    thread::Builder::new()
        .name(format!("layout-{lane}"))
        .stack_size(8 * 1024 * 1024)
        .spawn(move || {
            for Job { stamp, task } in rx {
                let key = match &task {
                    Task::Compile(_) => None,
                    Task::Render { key, .. } => Some(*key),
                };
                let result = catch_unwind(AssertUnwindSafe(|| task.run(&store)))
                    .unwrap_or_else(|_| Err(io::Error::other("layout worker panicked")));
                if tx
                    .send(Input::Finished {
                        lane,
                        stamp,
                        key,
                        result,
                    })
                    .is_err()
                {
                    break;
                }
            }
        })?;
    Ok(jobs)
}

fn serve(store: Store) -> io::Result<()> {
    let (tx, rx) = mpsc::sync_channel(32);
    let workers = (0..WORKERS)
        .map(|lane| worker(lane, store.clone(), tx.clone()))
        .collect::<io::Result<Vec<_>>>()?;
    thread::Builder::new().name("stdin".into()).spawn(move || {
        let result = read_requests(&tx);
        let _ = tx.send(Input::Eof(result));
    })?;
    let mut idle = (0..WORKERS).collect::<Vec<_>>();
    let mut session = Session::default();
    let mut out = io::BufWriter::new(io::stdout().lock());
    send(&mut out, None, Event::Ready)?;
    out.flush()?;
    let mut eof = false;
    for input in rx {
        match input {
            Input::Request(Request { v, id, command }) => {
                if v != VERSION {
                    send(
                        &mut out,
                        id,
                        Event::Error {
                            code: "version",
                            message: &format!("expected protocol v{VERSION}, got v{v}"),
                        },
                    )?;
                } else {
                    let shutdown = matches!(command, Command::Shutdown);
                    session.handle(&mut out, id, command)?;
                    if shutdown {
                        return out.flush();
                    }
                }
            }
            Input::Invalid(id, message) => send(
                &mut out,
                id,
                Event::Error {
                    code: "invalid_request",
                    message: &message,
                },
            )?,
            Input::Eof(result) => {
                result?;
                eof = true;
            }
            Input::Finished {
                lane,
                stamp,
                key,
                result,
            } => {
                idle.push(lane);
                session.finish(&mut out, stamp, key, result)?;
            }
        }
        out.flush()?;
        while !idle.is_empty() {
            let Some(job) = session.next_job() else { break };
            let lane = idle.pop().unwrap();
            workers[lane]
                .send(job)
                .map_err(|_| io::Error::other("layout worker disconnected"))?;
        }
        if eof && idle.len() == WORKERS {
            break;
        }
    }
    Ok(())
}

fn main() -> io::Result<()> {
    let args: Vec<_> = env::args_os().skip(1).collect();
    if args.len() == 1 && (args[0] == "--version" || args[0] == "-V") {
        println!("curtain-service {}", env!("CARGO_PKG_VERSION"));
        return Ok(());
    }
    if args.len() != 2 || args[0] != "--cache-dir" {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "usage: curtain-service --cache-dir /absolute/path/to/curtain",
        ));
    }
    serve(Store::new(PathBuf::from(&args[1]))?)
}
