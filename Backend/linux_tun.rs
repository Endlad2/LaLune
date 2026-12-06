// SPDX-License-Identifier: Apache-2.0
use anyhow::{bail, Context, Result};
use std::fs;
use std::net::Ipv4Addr;
use std::os::fd::{AsRawFd, BorrowedFd, OwnedFd};
use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
#[cfg(target_has_atomic = "64")]
use std::sync::atomic::AtomicU64;
#[cfg(not(target_has_atomic = "64"))]
use portable_atomic::AtomicU64;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UdpSocket;
use tokio::task::JoinHandle;

use crate::events::{Event, EventBus};

const TABLE: &str = "10620";
const PRIORITIES: [u32; 3] = [10620, 10621, 10622];

fn ip(args: &[String]) -> Result<String> {
    let output = Command::new("ip")
        .args(args)
        .output()
        .context("Не удалось запустить ip; на OpenWrt требуется ip-full")?;
    if !output.status.success() {
        bail!(
            "ip {}: {}",
            args.join(" "),
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

fn strings(args: &[&str]) -> Vec<String> {
    args.iter().map(|s| (*s).to_owned()).collect()
}

fn physical_default_route() -> Result<(Option<String>, String)> {
    let output = ip(&strings(&["-4", "route", "show", "default"]))?;
    for line in output.lines() {
        let fields: Vec<&str> = line.split_whitespace().collect();
        if fields.first().copied() != Some("default") { continue; }
        let gateway = fields.windows(2)
            .find(|w| w[0] == "via")
            .map(|w| w[1].to_string());
        let dev = fields.windows(2)
            .find(|w| w[0] == "dev")
            .map(|w| w[1].to_string())
            .context("В default route не найден dev")?;
        return Ok((gateway, dev));
    }
    bail!("Не найден физический IPv4 default route")
}

pub struct Routes {
    undo: Vec<Vec<String>>,
    dns: Option<(PathBuf, Vec<u8>, Vec<u8>)>,
    events: EventBus,
}

impl Routes {
    pub fn install(
        name: &str,
        dns: &str,
        uid: u32,
        full_tunnel: bool,
        bypass: &[String],
        events: EventBus,
    ) -> Result<Self> {
        let mut routes = Self {
            undo: Vec::new(),
            dns: None,
            events,
        };

        if !full_tunnel {
            return Ok(routes);
        }

        let installed = dns_content(dns)?;

        if !bypass.is_empty() {
            let (gateway, dev) = physical_default_route()?;
            for prefix in bypass {
                // ⚠️ replace, не add. Маршрут, оставшийся от прошлой сессии
                // (упавшее ядро, закрытое окно), делает `add` фатальным для
                // этой строки — «RTNETLINK answers: File exists» — и адрес
                // остаётся внутри туннеля. А это не косметика: пакет ядра к
                // TURN тогда уходит в TUN с MTU 1300, и всё, что больше
                // ~1272 байт, отбивается «message too long» — соединение
                // устанавливается, интернета нет.
                let mut args = vec!["-4".to_string(), "route".to_string(), "replace".to_string(), prefix.clone()];
                if let Some(gateway) = &gateway {
                    args.extend(["via".to_string(), gateway.clone()]);
                }
                args.extend(["dev".to_string(), dev.clone(), "metric".to_string(), "1".to_string()]);
                if let Err(error) = routes.add(args) {
                    routes.events.emit(Event::error(format!(
                        "Не удалось добавить bypass-маршрут {}: {}",
                        prefix, error
                    )));
                }
            }
        }

        if uid != 0 {
            // Остатки прошлой сессии — не повод отказывать в подключении.
            // Упавшее ядро, закрытое окно или снятый процесс оставляют и
            // правила, и таблицу; раньше это был bail!, то есть туннель не
            // поднимался вовсе, пока оператор не почистит вручную. Убираем
            // свои же следы и идём дальше — чужие правила при этом не трогаем,
            // отбор строго по нашим приоритетам и нашей таблице.
            let rules = ip(&strings(&["-N", "-4", "rule", "show"]))?;
            for line in rules.lines() {
                let priority = line
                    .split(':')
                    .next()
                    .and_then(|s| s.trim().parse::<u32>().ok());
                let ours = priority.is_some_and(|p| PRIORITIES.contains(&p))
                    || line.contains(&format!("lookup {TABLE}"));
                if !ours {
                    continue;
                }
                let Some(priority) = priority else { continue };
                if let Err(error) = ip(&strings(&[
                    "-4", "rule", "del", "priority", &priority.to_string(),
                ])) {
                    routes.events.emit(Event::log(format!(
                        "Не удалось снять прежнее правило {priority}: {error}"
                    )));
                }
            }
            // Таблицу чистим целиком: в ней живёт только наш default.
            let _ = ip(&strings(&["-4", "route", "flush", "table", TABLE]));
            routes.add(strings(&[
                "-4", "route", "add", "default", "dev", name, "table", TABLE,
            ]))?;
            routes.add(strings(&[
                "-4",
                "rule",
                "add",
                "priority",
                "10620",
                "uidrange",
                &format!("{uid}-{uid}"),
                "lookup",
                "main",
            ]))?;
            routes.add(strings(&[
                "-4",
                "rule",
                "add",
                "priority",
                "10621",
                "lookup",
                "main",
                "suppress_prefixlength",
                "0",
            ]))?;
            routes.add(strings(&[
                "-4", "rule", "add", "priority", "10622", "lookup", TABLE,
            ]))?;
        } else {
            // Без изолированного UID — один default на туннель, с метрикой.
            //
            // ⚠️ Не `add`: на любой машине уже есть default через физический
            // шлюз, и `ip route add default dev <tun>` падает с
            // "RTNETLINK answers: File exists". Ошибка уходила только в
            // событие, туннель объявлялся подключённым, ядро исправно писало
            // пакеты в TUN — и они там и оставались: интернета нет, а счётчики
            // растут. `replace` создаёт маршрут или обновляет свой же, поэтому
            // повторное подключение и остаток от упавшего прошлого раза его не
            // ломают.
            //
            // Метрика 5 ниже физической (100/600), поэтому default уходит в
            // туннель, а bypass-маршруты остаются на физическом шлюзе: у них
            // метрика 1 и более длинный префикс.
            routes.add(strings(&[
                "-4", "route", "replace", "default", "dev", name, "metric", "5",
            ]))?;
        }
        // Проверка, а не надежда. Маршрут мог не встать (чужое правило, гонка
        // с NetworkManager), и тогда пакет ядра к TURN уходит в собственный
        // туннель — туннель «подключён», а интернета нет. Молчаливая потеря
        // здесь стоила нескольких часов поисков, поэтому спрашиваем у ядра
        // напрямую и говорим громко, если ответ не тот.
        for prefix in bypass {
            let address = prefix.split('/').next().unwrap_or(prefix);
            let mut query = vec!["-4".to_string(), "route".to_string(), "get".to_string(), address.to_string()];
            if uid != 0 {
                query.push("uid".to_string());
                query.push(uid.to_string());
            }
            match ip(&query) {
                Ok(route) => {
                    if route.contains(&format!("dev {name}")) {
                        routes.events.emit(Event::error(format!(
                            "{address} ядра всё ещё уходит в туннель {name} — соединение с TURN замкнётся на себя"
                        )));
                    }
                }
                Err(error) => routes.events.emit(Event::error(format!(
                    "Не удалось проверить маршрут до {address}: {error}"
                ))),
            }
        }

        let path = PathBuf::from("/etc/resolv.conf");
        let previous = fs::read(&path).context("Чтение исходного resolv.conf")?;
        // Запись через существующий путь сохраняет симлинк resolv.conf.
        if let Err(error) = fs::write(&path, &installed) {
            fs::write(&path, &previous).context("Откат неудавшейся записи DNS")?;
            return Err(error).context("Настройка DNS для TUN");
        }
        routes.dns = Some((path, previous, installed));
        Ok(routes)
    }

    fn add(&mut self, args: Vec<String>) -> Result<()> {
        ip(&args)?;
        let mut undo = args;
        undo[2] = "del".into();
        self.undo.push(undo);
        Ok(())
    }
}

impl Drop for Routes {
    fn drop(&mut self) {
        if let Some((path, previous, installed)) = &self.dns {
            if fs::read(path).ok().as_deref() == Some(installed.as_slice()) {
                if let Err(error) = fs::write(path, previous) {
                    self.events.emit(Event::error(format!(
                        "Не удалось восстановить DNS: {error}"
                    )));
                }
            }
        }
        for args in self.undo.iter().rev() {
            if let Err(error) = ip(args) {
                self.events.emit(Event::error(format!(
                    "Не удалось удалить маршрут LaLune: {error}"
                )));
            }
        }
    }
}

fn dns_content(dns: &str) -> Result<Vec<u8>> {
    let mut text = String::new();
    for address in dns.split(',').map(str::trim) {
        let ip: Ipv4Addr = address.parse().context("Некорректный IPv4-адрес DNS")?;
        text.push_str(&format!("nameserver {ip}\n"));
    }
    if text.is_empty() {
        bail!("Не указан DNS для TUN");
    }
    Ok(text.into_bytes())
}

fn tun_config(name: &str) -> Result<tun::Configuration> {
    if unsafe { libc::geteuid() } != 0 {
        bail!("Создание Linux TUN требует root/CAP_NET_ADMIN");
    }

    // На обычных desktop-дистрибутивах модуль tun может ещё не быть
    // загружен к моменту первого подключения. Пробуем загрузить его до
    // обращения к /dev/net/tun и возвращаем понятную ошибку, если узла
    // устройства всё равно нет.
    if !std::path::Path::new("/dev/net/tun").exists() {
        let _ = Command::new("modprobe").arg("tun").status();
    }
    if !std::path::Path::new("/dev/net/tun").exists() {
        bail!("/dev/net/tun недоступен; загрузите модуль tun (modprobe tun)");
    }

    let mut config = tun::Configuration::default();
    config.name(name);
    Ok(config)
}

/// Поднимает SO_RCVBUF/SO_SNDBUF моста до 8 МиБ.
///
/// Значение просим «на всякий случай» большое: Linux молча урезает его до
/// net.core.rmem_max, поэтому ошибки здесь нет и быть не должно — если ядро
/// дало меньше, работает меньше. Отказ setsockopt не фатален: туннель
/// поднимется и на дефолтном буфере, просто под нагрузкой будет терять пакеты.
fn tune_socket_buffers(socket: &std::net::UdpSocket) {
    use std::os::fd::AsRawFd;
    const SIZE: libc::c_int = 8 * 1024 * 1024;
    for option in [libc::SO_RCVBUF, libc::SO_SNDBUF] {
        unsafe {
            libc::setsockopt(
                socket.as_raw_fd(),
                libc::SOL_SOCKET,
                option,
                &SIZE as *const libc::c_int as *const libc::c_void,
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            );
        }
    }
}

/// Отдаёт дескриптор TUN ядру MRTT по unix-сокету (SCM_RIGHTS).
///
/// Ядро поднимает слушающий сокет только после того, как получит конфиг от
/// сервера, поэтому первая попытка соединения может не удаться: ждём сокет,
/// но не бесконечно, чтобы подключение не зависло навсегда.
fn send_fd_to_core(socket_path: &std::path::Path, fd: i32) -> Result<()> {
    use std::os::unix::net::UnixStream;
    use std::time::{Duration, Instant};

    let deadline = Instant::now() + Duration::from_secs(20);
    let stream = loop {
        match UnixStream::connect(socket_path) {
            Ok(stream) => break stream,
            Err(error) => {
                if Instant::now() >= deadline {
                    bail!(
                        "Ядро MRTT не приняло TUN за 20 с: {error} (сокет {})",
                        socket_path.display()
                    );
                }
                std::thread::sleep(Duration::from_millis(200));
            }
        }
    };

    let payload = [0u8; 4];
    let iov = [libc::iovec {
        iov_base: payload.as_ptr() as *mut libc::c_void,
        iov_len: payload.len(),
    }];
    let space = unsafe { libc::CMSG_SPACE(std::mem::size_of::<libc::c_int>() as u32) } as usize;
    let mut control = vec![0u8; space];
    let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
    message.msg_iov = iov.as_ptr() as *mut libc::iovec;
    message.msg_iovlen = 1;
    message.msg_control = control.as_mut_ptr() as *mut libc::c_void;
    // `as _` — не лень: в libc это size_t, то есть usize на 64-битных целях и
    // u32 на 32-битных (mips/armv5/i386 у OpenWRT). Явный `as usize` собирался
    // только на 64-битных.
    message.msg_controllen = space as _;

    let sent = unsafe {
        let header = libc::CMSG_FIRSTHDR(&message);
        if header.is_null() {
            bail!("Не удалось подготовить SCM_RIGHTS для TUN");
        }
        (*header).cmsg_level = libc::SOL_SOCKET;
        (*header).cmsg_type = libc::SCM_RIGHTS;
        (*header).cmsg_len = libc::CMSG_LEN(std::mem::size_of::<libc::c_int>() as u32) as _;
        std::ptr::copy_nonoverlapping(
            &fd as *const libc::c_int,
            libc::CMSG_DATA(header) as *mut libc::c_int,
            1,
        );
        libc::sendmsg(stream.as_raw_fd(), &message, 0)
    };
    if sent < 0 {
        bail!(
            "Отправка TUN ядру MRTT: {}",
            std::io::Error::last_os_error()
        );
    }
    Ok(())
}

fn configure_interface(name: &str, address: Ipv4Addr, mtu: u16, events: &EventBus) -> Result<()> {
    // Конфигурируем и проверяем интерфейс ДО смены default route.
    // Если хоть один шаг не удался, функция вернёт ошибку, fd закроется и
    // физическая сеть останется основным маршрутом.
    ip(&vec![
        "-4".into(), "addr".into(), "replace".into(),
        format!("{address}/32"), "dev".into(), name.into(),
    ]).context("Назначение IPv4-адреса Linux TUN")?;
    ip(&vec![
        "link".into(), "set".into(), "dev".into(), name.into(),
        "mtu".into(), mtu.to_string(), "up".into(),
    ]).context("Поднятие Linux TUN")?;

    let link = ip(&vec![
        "-details".into(), "link".into(), "show".into(), "dev".into(), name.into(),
    ]).context("Проверка созданного Linux TUN")?;
    if !link.contains("UP") {
        bail!("Linux TUN {name} создан, но интерфейс не перешёл в состояние UP");
    }
    let addr = ip(&vec![
        "-4".into(), "addr".into(), "show".into(), "dev".into(), name.into(),
    ]).context("Проверка адреса Linux TUN")?;
    if !addr.contains(&format!("inet {address}/32")) {
        bail!("Linux TUN {name} создан без ожидаемого адреса {address}/32");
    }

    events.emit(Event::log(format!(
        "[TUN] Linux interface ready: {name} {address}/32 mtu={mtu}"
    )));
    Ok(())
}

pub fn open_tots_fd(name: &str, device_id: &str, mtu: u16, events: &EventBus) -> Result<(OwnedFd, Ipv4Addr)> {
    use sha2::{Digest, Sha256};

    let id = uuid::Uuid::parse_str(device_id).context("Некорректный ToTS device_id")?;
    let digest = Sha256::digest(id.as_bytes());
    let address = Ipv4Addr::new(10, 77, 1 + digest[0] % 253, 1 + digest[1] % 253);
    let dev = tun::create(&tun_config(name)?).context("Создание ToTS TUN")?;
    configure_interface(name, address, mtu, events)?;
    // The device owns the original descriptor. Duplicate it for the child.
    let fd = unsafe { BorrowedFd::borrow_raw(dev.as_raw_fd()) };
    Ok((fd.try_clone_to_owned()?, address))
}

pub struct Session {
    handle: Option<JoinHandle<()>>,
}

impl Session {
    pub fn start(
        name: &str,
        address: &str,
        dns: &str,
        mtu: u16,
        core_port: u16,
        uid: u32,
        running: Arc<AtomicBool>,
        rx: Arc<AtomicU64>,
        tx: Arc<AtomicU64>,
        events: EventBus,
        full_tunnel: bool,
        bypass: Vec<String>,
    ) -> Result<Self> {
        let address: Ipv4Addr = address.parse().context("Некорректный адрес TUN")?;
        let config = tun_config(name)?;
        let dev = tun::create_as_async(&config)
            .context("Создание Linux TUN (нужны root/CAP_NET_ADMIN и /dev/net/tun)")?;
        configure_interface(name, address, mtu, &events)?;

        let socket = UdpSocket::from_std({
            let socket = std::net::UdpSocket::bind("127.0.0.1:0")?;
            socket.connect((Ipv4Addr::LOCALHOST, core_port))?;
            // ⚠️ Буферы — не украшение. Мост качает весь трафик машины через
            // один UDP-сокет, а ядро MRTT/CSQTT шлёт в него со всех своих
            // воркеров (девять по умолчанию). Дефолтный rmem (~208 КиБ) на
            // несколько мегабит уже переполняется: ядро отправляет пакеты, а
            // мост их не успевает забрать — и они теряются молча, потому что
            // UDP. Снаружи это выглядит как «запросы уходят, ответы не
            // приходят»: аплинк растёт, даунлинк стоит. На Windows те же 8 МиБ
            // выставляются в start_tun_windows по той же причине.
            tune_socket_buffers(&socket);
            socket.set_nonblocking(true)?;
            socket
        })?;
        let routes = Routes::install(name, dns, uid, full_tunnel, &bypass, events.clone())?;
        rx.store(0, Ordering::Relaxed);
        tx.store(0, Ordering::Relaxed);
        running.store(true, Ordering::Release);
        let handle = tokio::spawn(async move {
            // Drop восстанавливает сеть и при штатном завершении, и при abort.
            let (mut reader, mut writer) = tokio::io::split(dev);
            let _routes = routes;
            let mut outgoing = vec![0u8; 65535];
            let mut incoming = vec![0u8; 65535];
            let result: Result<()> = async {
                loop {
                    tokio::select! {
                        result = reader.read(&mut outgoing) => {
                            let n = result?;
                            if n == 0 { bail!("TUN закрыт"); }
                            if socket.send(&outgoing[..n]).await? != n { bail!("Неполная отправка пакета ядру"); }
                            tx.fetch_add(n as u64, Ordering::Relaxed);
                        }
                        result = socket.recv(&mut incoming) => {
                            let n = result?;
                            // Один write соответствует одному IP-пакету TUN.
                            if writer.write(&incoming[..n]).await? != n { bail!("Неполная запись пакета в TUN"); }
                            rx.fetch_add(n as u64, Ordering::Relaxed);
                        }
                    }
                }
            }.await;
            running.store(false, Ordering::Release);
            if let Err(error) = result {
                events.emit(Event::error(format!("TUN-мост остановлен: {error}")));
                events.emit(Event::status(false));
            }
        });
        Ok(Self {
            handle: Some(handle),
        })
    }

    /// Поднимает TUN и отдаёт его дескриптор ядру MRTT (режим rawtun).
    ///
    /// Ядро MRTT на Linux не создаёт интерфейс само: оно ждёт дескриптор на
    /// unix-сокете и делает `disp.AttachTUN(fd)`, после чего пакеты из TUN
    /// попадают прямо в диспетчер воркеров. UDP-моста здесь нет — именно это
    /// убирает копирование через loopback, лишнюю пару сокетов и потолок MTU
    /// на мосту. Так же устроен MRTT в Rawline.
    ///
    /// Дескриптор после отправки закрывается: интерфейс живёт, пока открыта
    /// копия у ядра, и исчезает вместе с ним. Так не бывает состояния, когда
    /// маршруты ведут в TUN, который уже никто не читает.
    #[allow(clippy::too_many_arguments)]
    pub fn start_mrtt(
        name: &str,
        address: &str,
        dns: &str,
        mtu: u16,
        socket_path: &std::path::Path,
        uid: u32,
        running: Arc<AtomicBool>,
        events: EventBus,
        full_tunnel: bool,
        bypass: Vec<String>,
    ) -> Result<Self> {
        let address: Ipv4Addr = address.parse().context("Некорректный адрес TUN")?;
        let dev = tun::create(&tun_config(name)?)
            .context("Создание Linux TUN для MRTT (нужны root/CAP_NET_ADMIN и /dev/net/tun)")?;
        configure_interface(name, address, mtu, &events)?;
        let routes = Routes::install(name, dns, uid, full_tunnel, &bypass, events.clone())?;

        let fd = unsafe { BorrowedFd::borrow_raw(dev.as_raw_fd()) };
        send_fd_to_core(socket_path, fd.as_raw_fd())?;
        drop(dev);
        events.emit(Event::log(format!(
            "[TUN] {name} передан ядру MRTT по {} (UDP-мост не используется)",
            socket_path.display()
        )));

        running.store(true, Ordering::Release);
        let handle = tokio::spawn(async move {
            // Держим маршруты живыми; Drop снимает их при остановке.
            let _routes = routes;
            while running.load(Ordering::Acquire) {
                tokio::time::sleep(std::time::Duration::from_millis(500)).await;
            }
        });
        Ok(Self {
            handle: Some(handle),
        })
    }

    pub async fn stop(mut self) {
        if let Some(handle) = self.handle.take() {
            handle.abort();
            let _ = handle.await;
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        if let Some(handle) = &self.handle {
            handle.abort();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Протокол передачи TUN — единственное место, где LaLune и ядро MRTT
    /// должны понять друг друга без общего кода: дескриптор уходит одним
    /// SCM_RIGHTS, ядро читает его через ReadMsgUnix. Ошибка здесь выглядит
    /// как «ядро запустилось, TUN не появился, интернета нет», поэтому
    /// проверяем, что дескриптор доходит и это тот самый файл.
    #[test]
    fn hands_the_descriptor_to_a_listening_core() {
        use std::io::Read;
        use std::os::unix::io::{AsRawFd, FromRawFd};
        use std::os::unix::net::UnixListener;

        let dir = std::env::temp_dir().join(format!("lalune-fd-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("tun.sock");
        let _ = std::fs::remove_file(&path);
        let listener = UnixListener::bind(&path).unwrap();

        // Что отдаём: узнаваемый файл, чтобы сравнить содержимое после приёма.
        let source = dir.join("payload");
        std::fs::write(&source, b"tun-descriptor").unwrap();
        let file = std::fs::File::open(&source).unwrap();
        let fd = file.as_raw_fd();
        let sender = std::thread::spawn(move || send_fd_to_core(&path, fd));

        let (stream, _) = listener.accept().unwrap();
        let (received, control_len) = receive_fd(&stream);
        sender.join().unwrap().expect("send_fd_to_core");

        let mut content = String::new();
        unsafe { std::fs::File::from_raw_fd(received) }
            .read_to_string(&mut content)
            .unwrap();
        assert!(control_len > 0, "дескриптор не пришёл с сообщением");
        assert_eq!(content, "tun-descriptor");
        std::fs::remove_dir_all(&dir).ok();
    }

    /// Принимает одно сообщение с дескриптором — ровно так, как это делает
    /// `recvTunFD` в ядре MRTT (ReadMsgUnix + ParseUnixRights).
    fn receive_fd(stream: &std::os::unix::net::UnixStream) -> (i32, usize) {
        use std::os::unix::io::AsRawFd;
        let mut payload = [0u8; 4];
        let mut control = vec![0u8; unsafe {
            libc::CMSG_SPACE(std::mem::size_of::<libc::c_int>() as u32)
        } as usize];
        let mut iov = libc::iovec {
            iov_base: payload.as_mut_ptr() as *mut libc::c_void,
            iov_len: payload.len(),
        };
        let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
        message.msg_iov = &mut iov;
        message.msg_iovlen = 1;
        message.msg_control = control.as_mut_ptr() as *mut libc::c_void;
        message.msg_controllen = control.len() as _;
        let read = unsafe { libc::recvmsg(stream.as_raw_fd(), &mut message, 0) };
        assert!(read >= 0, "recvmsg: {}", std::io::Error::last_os_error());
        let control_len = message.msg_controllen as usize;
        let header = unsafe { libc::CMSG_FIRSTHDR(&message) };
        assert!(!header.is_null(), "нет контрольного сообщения");
        unsafe {
            assert_eq!((*header).cmsg_type, libc::SCM_RIGHTS);
            let fd = std::ptr::read_unaligned(libc::CMSG_DATA(header) as *const libc::c_int);
            (fd, control_len)
        }
    }

    #[test]
    fn validates_dns_before_changing_network() {
        assert_eq!(
            dns_content("1.1.1.1, 8.8.8.8").unwrap(),
            b"nameserver 1.1.1.1\nnameserver 8.8.8.8\n"
        );
        assert!(dns_content("1.1.1.1\nanything").is_err());
        assert!(dns_content("").is_err());
    }
}
