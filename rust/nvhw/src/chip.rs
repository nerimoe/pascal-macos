//! Chip identification from `PMC_BOOT_0`.

/// Decoded `PMC_BOOT_0`. Layout as in nvkm_device_ctor: chipset in bits 28:20
/// (the top bits pick the architecture), stepping in bits 7:0.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ChipId {
    pub chipset: u16,
    pub revision: u8,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Arch {
    Maxwell,
    Pascal,
    Volta,
    Turing,
    Other,
}

impl ChipId {
    pub fn from_boot0(boot0: u32) -> Self {
        Self { chipset: ((boot0 >> 20) & 0x1ff) as u16, revision: (boot0 & 0xff) as u8 }
    }

    /// nouveau's card_type = chipset & 0x1f0.
    pub fn arch(self) -> Arch {
        match self.chipset & 0x1f0 {
            0x110 | 0x120 => Arch::Maxwell,
            0x130 => Arch::Pascal,
            0x140 => Arch::Volta,
            0x160 => Arch::Turing,
            _ => Arch::Other,
        }
    }

    pub fn name(self) -> &'static str {
        match self.chipset {
            0x130 => "GP100",
            0x132 => "GP102",
            0x134 => "GP104",
            0x136 => "GP106",
            0x137 => "GP107",
            0x138 => "GP108",
            _ => "unknown",
        }
    }

    /// The only chip this project targets.
    pub fn is_gp108(self) -> bool {
        self.chipset == 0x138
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_gp108_a1() {
        let id = ChipId::from_boot0(0x138000a1);
        assert_eq!(id, ChipId { chipset: 0x138, revision: 0xa1 });
        assert_eq!(id.arch(), Arch::Pascal);
        assert_eq!(id.name(), "GP108");
        assert!(id.is_gp108());
    }

    #[test]
    fn turing_is_not_pascal() {
        assert_eq!(ChipId::from_boot0(0x164000a1).arch(), Arch::Turing);
    }
}
