// Copyright (c) 2026 Yakuza authors
//
// SPDX-License-Identifier: Apache-2.0

//! The `policyd` binary: argument handling and the transport. All decisions live in `lib.rs`.

use std::env;
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io;
use std::os::fd::BorrowedFd;
use std::path::PathBuf;
use std::process::ExitCode;

use anyhow::{bail, ensure, Context, Result};
use policyd::{serve, Admission, Evaluator, OWNER_FILE};

struct Options {
    policy: PathBuf,
    owner: PathBuf,
    fd: Option<i32>,
}

fn parse_args<I: Iterator<Item = OsString>>(mut args: I) -> Result<Options> {
    let mut policy = None;
    let mut owner = PathBuf::from(OWNER_FILE);
    let mut fd = None;
    while let Some(arg) = args.next() {
        if arg.as_os_str() == OsStr::new("--owner") {
            let value = args.next().context("--owner needs a path")?;
            owner = PathBuf::from(value);
            continue;
        }
        if arg.as_os_str() == OsStr::new("--fd") {
            let value = args.next().context("--fd needs a descriptor number")?;
            let Ok(text) = value.into_string() else {
                bail!("--fd is not a number");
            };
            let number: i32 = text.parse().context("--fd is not a number")?;
            if number < 0 {
                bail!("--fd must not be negative");
            }
            fd = Some(number);
            continue;
        }
        if let Some(option) = arg.to_str() {
            ensure!(!option.starts_with("--"), "unknown option: {option}");
        }
        if policy.is_none() {
            policy = Some(PathBuf::from(arg));
        } else {
            let argument = arg.to_string_lossy();
            bail!("unexpected argument: {argument}");
        }
    }
    let policy =
        policy.context("usage: policyd <policy-file> [--owner <owner-file>] [--fd <n>]")?;
    Ok(Options { policy, owner, fd })
}

fn open_fd(fd: i32) -> Result<(File, File)> {
    // SAFETY: the descriptor is the inherited endpoint named on the command line; borrowing it
    // does not close it, and each owned copy is an independent duplicate.
    let borrowed = unsafe { BorrowedFd::borrow_raw(fd) };
    let reader = borrowed.try_clone_to_owned();
    let reader_context = format!("could not duplicate --fd {fd} for reading");
    let reader = reader.with_context(move || reader_context)?;
    let writer = borrowed.try_clone_to_owned();
    let writer_context = format!("could not duplicate --fd {fd} for writing");
    let writer = writer.with_context(move || writer_context)?;
    Ok((File::from(reader), File::from(writer)))
}

fn run() -> Result<()> {
    let options = parse_args(env::args_os().skip(1))?;
    let policy_path = options.policy.display();
    let evaluator = Evaluator::load(&options.policy).map_err(|error| {
        error.context(format!("cannot start without a good policy: {policy_path}"))
    })?;
    let admission = match Admission::from_owner_file(&options.owner) {
        Ok(admission) => admission,
        Err(error) => {
            eprintln!("policyd: no deploy owner; every container is refused: {error:#}");
            Admission::refusing(format!("{error:#}"))
        }
    };
    match options.fd {
        Some(fd) => {
            let (mut reader, mut writer) = open_fd(fd)?;
            serve(&mut reader, &mut writer, evaluator, admission)
        }
        None => {
            let stdin = io::stdin();
            let stdout = io::stdout();
            serve(stdin.lock(), stdout.lock(), evaluator, admission)
        }
    }
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("policyd: {error:#}");
            ExitCode::FAILURE
        }
    }
}
