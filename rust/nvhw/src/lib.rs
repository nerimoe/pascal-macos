//! NVIDIA Pascal (GP10x) hardware definitions and bring-up logic.
//!
//! `no_std` and allocation-free so the same code runs inside an XNU kext
//! (linked as a static library behind a thin IOKit C++ shim) and in host-side
//! unit tests against mock register files.
//!
//! Register offsets and decode rules follow Linux nouveau's nvkm (MIT); the
//! source of each one is noted next to it.
#![no_std]

#[cfg(test)]
extern crate std;

pub mod acr;
pub mod alloc;
pub mod bindings;
mod backup;
pub mod cbc;
pub mod chip;
pub mod device;
pub mod devinit;
pub mod falcon;
pub mod fw;
pub mod gpu;
pub mod gr;
pub mod io;
pub mod pci;
pub mod platform;
pub mod pmu;
pub mod pcie;
pub mod pramin;
pub mod probe;
pub mod push;
pub mod regs;
pub mod sec2;
pub mod top;
pub mod vbios;
