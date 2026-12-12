// SPDX-License-Identifier: Apache-2.0

use std::{
    io::IoSliceMut,
    os::fd::{AsRawFd, FromRawFd, OwnedFd},
};

use anyhow::{Context, Result, ensure};
use nix::sys::socket::{
    AddressFamily, ControlMessageOwned, MsgFlags, SockFlag, SockType, UnixAddr, connect, recvmsg,
    socket,
};
use tun2proxy::{Args, CancellationToken};

fn receive_descriptor(name: &str) -> Result<OwnedFd> {
    let peer = UnixAddr::new_abstract(name.as_bytes())?;
    let socket = socket(
        AddressFamily::Unix,
        SockType::Stream,
        SockFlag::SOCK_CLOEXEC,
        None,
    )?;
    connect(socket.as_raw_fd(), &peer)?;
    let mut payload = [0; 1];
    let mut control = nix::cmsg_space!([std::os::fd::RawFd; 1]);
    let mut buffer = [IoSliceMut::new(&mut payload)];
    let message = recvmsg::<()>(
        socket.as_raw_fd(),
        &mut buffer,
        Some(&mut control),
        MsgFlags::MSG_CMSG_CLOEXEC,
    )?;
    let mut descriptors = Vec::new();
    for control in message.cmsgs()? {
        if let ControlMessageOwned::ScmRights(fds) = control {
            // SCM_RIGHTS transfers ownership of these descriptors to this process.
            descriptors.extend(
                fds.into_iter()
                    .map(|fd| unsafe { OwnedFd::from_raw_fd(fd) }),
            );
        }
    }
    ensure!(
        message.bytes == 1 && descriptors.len() == 1,
        "invalid Android VPN descriptor"
    );
    descriptors.pop().context("missing Android VPN descriptor")
}

pub async fn tunnel(args: Args, socket_name: &str, shutdown: CancellationToken) -> Result<()> {
    let fd = receive_descriptor(socket_name)?;
    let mut config = tun::Configuration::default();
    // Android supplies a non-blocking packet socket with the same framing as its TUN.
    config.raw_fd(fd.as_raw_fd()).close_fd_on_drop(false);
    let device = tun::create_as_async(&config)?;
    println!("JOREY_TUN_READY android");
    let result = tun2proxy::run(device, super::MTU, args, shutdown).await;
    drop(fd);
    result.map_err(|error| anyhow::anyhow!("{error}"))?;
    Ok(())
}
