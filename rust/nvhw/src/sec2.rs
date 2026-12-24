//! SEC2 LS RTOS: start it after ACR, read its init message, and ask it to
//! bootstrap FECS/GPCCS. Polling only (no interrupts).
//! docs/spec/gp108-acr-gr-compute.md §5 (nouveau engine/sec2/gp102.c, falcon/{cmdq,msgq}.c).

use crate::acr::Sec2Info;
use crate::falcon::Falcon;
use crate::gpu::{GpuError, Gpu, Result};
use crate::platform::Platform;

#[derive(Clone, Copy, Debug, Default)]
pub struct Queue {
    pub head_reg: u32,
    pub tail_reg: u32,
    pub offset: u32,
    pub size: u32,
}

#[derive(Clone, Copy, Debug)]
pub struct Sec2 {
    pub info: Sec2Info,
    pub cmdq: Queue,
    pub msgq: Queue,
    seq: u8,
}

const UNIT_INIT: u8 = 0x01;
const UNIT_ACR: u8 = 0x08;

fn wait_msg<P: Platform + ?Sized>(f: &Falcon<'_, P>, p: &P, q: &Queue, ms: u32) -> bool {
    for _ in 0..ms * 10 {
        if f.rd(q.head_reg) != f.rd(q.tail_reg) {
            return true;
        }
        p.delay_us(100);
    }
    false
}

impl Sec2 {
    /// nvkm_sec2_init + gp102_sec2_initmsg.
    pub fn start<P: Platform + ?Sized>(g: &Gpu<'_, P>, info: Sec2Info) -> Result<Self> {
        let p = g.p;
        let f = Falcon::new(p, info.base);
        f.wr(0x014, 0xffff_ffff);
        f.start_ls();
        // the init message arrives on queue index 0
        let boot_q = Queue { head_reg: 0xa30, tail_reg: 0xa34, offset: 0, size: 0 };
        if !wait_msg(&f, p, &boot_q, 1000) {
            p.log(format_args!(
                "SEC2: no init message; cpuctl {:#x} mbox0 {:#x} irqstat {:#x}",
                f.rd(0x100),
                f.rd(0x040),
                f.rd(0x008)
            ));
            return Err(GpuError::Sec2("init message timeout", f.rd(0x100)));
        }
        let pos = f.rd(0xa34);
        let mut m = [0u8; 0x20];
        f.read_dmem_or_emem(pos, &mut m);
        if m[0] != UNIT_INIT || m[1] != 0x20 || m[4] != 0 {
            return Err(GpuError::Sec2("bad init message", u32::from_le_bytes([m[0], m[1], m[2], m[3]])));
        }
        f.wr(0xa34, pos + 0x20);
        let mut cmdq = Queue::default();
        let mut msgq = Queue::default();
        for i in 0..2usize {
            let o = 8 + i * 8;
            let offset = u32::from_le_bytes([m[o], m[o + 1], m[o + 2], m[o + 3]]);
            let size = u32::from(u16::from_le_bytes([m[o + 4], m[o + 5]]));
            let index = u32::from(m[o + 6]);
            let id = m[o + 7];
            if id == 1 {
                msgq = Queue { head_reg: 0xa30 + index * 8, tail_reg: 0xa34 + index * 8, offset, size };
            } else {
                cmdq = Queue { head_reg: 0xa00 + index * 8, tail_reg: 0xa04 + index * 8, offset, size };
            }
        }
        f.mask(0x004, 0x40, 0x40);
        p.log(format_args!("SEC2: RTOS up; cmdq {cmdq:x?} msgq {msgq:x?}"));
        Ok(Self { info, cmdq, msgq, seq: 0 })
    }

    /// nvkm_falcon_cmdq_send (REWIND handling included).
    fn send<P: Platform + ?Sized>(&mut self, f: &Falcon<'_, P>, cmd: &mut [u8]) -> Result<u8> {
        let seq = self.seq;
        self.seq = (self.seq + 1) & 0xf;
        cmd[2] = 0x3;
        cmd[3] = seq;
        let size = (cmd.len() as u32).next_multiple_of(4);
        let q = self.cmdq;
        let mut head = f.rd(q.head_reg);
        let tail = f.rd(q.tail_reg);
        if head >= tail && size > q.offset + q.size - head - 4 {
            f.write_dmem_or_emem(head, &[0x00, 0x04, 0, 0]); // REWIND
            head = q.offset;
        }
        f.write_dmem_or_emem(head, cmd);
        f.wr(q.head_reg, head + size);
        Ok(seq)
    }

    /// nvkm_falcon_msgq_recv: one message into `out`, returns its size.
    fn recv<P: Platform + ?Sized>(&self, f: &Falcon<'_, P>, out: &mut [u8; 128]) -> usize {
        let q = self.msgq;
        let head = f.rd(q.head_reg);
        let mut pos = f.rd(q.tail_reg);
        if head < pos {
            pos = q.offset;
        }
        f.read_dmem_or_emem(pos, &mut out[..4]);
        let size = (out[1] as usize).clamp(4, 128);
        f.read_dmem_or_emem(pos + 4, &mut out[4..size]);
        f.wr(q.tail_reg, pos + (size as u32).next_multiple_of(4));
        size
    }

    /// ACR_CMD_BOOTSTRAP_FALCON (gp102_sec2_acr_bootstrap_falcon).
    pub fn bootstrap_falcon<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, falcon_id: u32) -> Result<()> {
        let p = g.p;
        let f = Falcon::new(p, self.info.base);
        let mut cmd = [0u8; 16];
        cmd[0] = UNIT_ACR;
        cmd[1] = 0x10;
        cmd[4] = 0x00; // BOOTSTRAP_FALCON
        cmd[12..16].copy_from_slice(&falcon_id.to_le_bytes());
        let seq = self.send(&f, &mut cmd)?;
        if !wait_msg(&f, p, &self.msgq, 1000) {
            return Err(GpuError::Sec2("bootstrap reply timeout", falcon_id));
        }
        let mut m = [0u8; 128];
        let n = self.recv(&f, &mut m);
        f.mask(0x004, 0x40, 0x40);
        if n != 16 {
            p.log(format_args!("SEC2: bootstrap falcon {falcon_id}: unexpected reply {:02x?}", &m[..n]));
            return Err(GpuError::Sec2("bootstrap reply size", n as u32));
        }
        let err = u32::from_le_bytes([m[8], m[9], m[10], m[11]]);
        let fid = u32::from_le_bytes([m[12], m[13], m[14], m[15]]);
        p.log(format_args!("SEC2: bootstrap falcon {falcon_id}: reply unit {:#x} seq {} size {n} error {err:#x} falcon {fid}", m[0], m[3]));
        if m[0] != UNIT_ACR || m[3] != seq || err != 0 || fid != falcon_id {
            return Err(GpuError::Sec2("bootstrap failed", err));
        }
        Ok(())
    }
}
