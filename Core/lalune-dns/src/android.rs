// SPDX-License-Identifier: Apache-2.0
use crate::{start, Config};
use jni::{
    objects::{JClass, JObjectArray, JString},
    sys::jstring,
    JNIEnv,
};
use std::{
    io,
    ptr::null_mut,
    sync::{mpsc, Mutex},
    thread,
};
use tokio::sync::oneshot;

struct Worker {
    stop: oneshot::Sender<()>,
    thread: thread::JoinHandle<()>,
}
impl Worker {
    fn stop(self) {
        let _ = self.stop.send(());
        let _ = self.thread.join();
    }
}

static WORKER: Mutex<Option<Worker>> = Mutex::new(None);

// The runtime is not created on Java's main thread. The calling Java thread
// waits only for the bounded readiness check, never for worker lifetime.
fn start_worker(config: Config) -> io::Result<String> {
    let mut slot = WORKER
        .lock()
        .map_err(|_| io::Error::other("DNS worker lock"))?;
    if let Some(worker) = slot.as_ref() {
        if !worker.thread.is_finished() {
            return Err(io::Error::new(
                io::ErrorKind::AlreadyExists,
                "DNS resolver is already running",
            ));
        }
    }
    if let Some(worker) = slot.take() {
        worker.stop();
    }
    let (ready_tx, ready_rx) = mpsc::sync_channel(1);
    let (stop, stopped) = oneshot::channel();
    let thread = thread::Builder::new()
        .name("lalune-dns".into())
        .spawn(move || {
            let runtime = match tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                Ok(runtime) => runtime,
                Err(error) => {
                    let _ = ready_tx.send(Err(error));
                    return;
                }
            };
            runtime.block_on(async move {
                match start(config).await {
                    Ok(mut running) => {
                        let line = format!("READY {} {}", running.mode, running.addr);
                        if ready_tx.send(Ok(line)).is_ok() {
                            tokio::select! {
                                _ = stopped => {},
                                _ = running.wait() => {},
                            }
                        }
                        // Dropping Running closes both local listeners and all in-flight queries.
                    }
                    Err(error) => {
                        let _ = ready_tx.send(Err(error));
                    }
                }
            });
        })?;
    let worker = Worker { stop, thread };
    match ready_rx.recv() {
        Ok(Ok(line)) => {
            *slot = Some(worker);
            Ok(line)
        }
        other => {
            worker.stop();
            match other {
                Ok(Err(error)) => Err(error),
                _ => Err(io::Error::other("DNS worker terminated before readiness")),
            }
        }
    }
}

fn args(env: &mut JNIEnv<'_>, args: JObjectArray<'_>) -> jni::errors::Result<Vec<String>> {
    let count = env.get_array_length(&args)?;
    if count > 40 {
        return Err(jni::errors::Error::NullPtr("too many DNS options"));
    }
    let mut values = Vec::with_capacity(count as usize);
    for index in 0..count {
        let arg = env.get_object_array_element(&args, index)?;
        let s = JString::from(arg);
        let value: String = env.get_string(&s)?.into();
        values.push(value);
        env.delete_local_ref(s)?;
    }
    Ok(values)
}

#[no_mangle]
pub extern "system" fn Java_com_lalune_lalune_LaluneDns_nativeStart(
    mut env: JNIEnv<'_>,
    _class: JClass<'_>,
    options: JObjectArray<'_>,
) -> jstring {
    let result = args(&mut env, options)
        .map_err(|error| io::Error::other(error.to_string()))
        .and_then(Config::from_args)
        .and_then(start_worker);
    match result {
        Ok(line) => match env.new_string(line) {
            Ok(value) => value.into_raw(),
            Err(_) => {
                stop_worker();
                null_mut()
            }
        },
        Err(error) => {
            let _ = env.throw_new("java/io/IOException", error.to_string());
            null_mut()
        }
    }
}

fn stop_worker() {
    if let Ok(mut slot) = WORKER.lock() {
        if let Some(worker) = slot.take() {
            worker.stop();
        }
    }
}

#[no_mangle]
pub extern "system" fn Java_com_lalune_lalune_LaluneDns_nativeStop(
    _env: JNIEnv<'_>,
    _class: JClass<'_>,
) {
    stop_worker();
}
