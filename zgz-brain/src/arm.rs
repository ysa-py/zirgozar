//! Strategy arms. Every arm must be installable, configurable and observable
//! before it is enabled. An arm that cannot be verified stays unhealthy and is
//! never selected.

use crate::core_adapter::CoreKind;
use crate::json::Value;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum ArmId {
    RealityVision,
    Xhttp,
    Hysteria2Salamander,
    TuicV5,
    ShadowTlsV3,
    AmneziaWgH1,
    AmneziaWgH2,
    AmneziaWgH3,
    AmneziaWgH4,
    AmneziaWgI1,
    AmneziaWgI2,
    AmneziaWgI3,
    AmneziaWgI4,
    AmneziaWgI5,
    WarpMasque,
    DesyncPreset,
}

impl ArmId {
    pub const ALL: [ArmId; 16] = [
        ArmId::RealityVision,
        ArmId::Xhttp,
        ArmId::Hysteria2Salamander,
        ArmId::TuicV5,
        ArmId::ShadowTlsV3,
        ArmId::AmneziaWgH1,
        ArmId::AmneziaWgH2,
        ArmId::AmneziaWgH3,
        ArmId::AmneziaWgH4,
        ArmId::AmneziaWgI1,
        ArmId::AmneziaWgI2,
        ArmId::AmneziaWgI3,
        ArmId::AmneziaWgI4,
        ArmId::AmneziaWgI5,
        ArmId::WarpMasque,
        ArmId::DesyncPreset,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            ArmId::RealityVision => "reality_vision",
            ArmId::Xhttp => "xhttp",
            ArmId::Hysteria2Salamander => "hysteria2_salamander",
            ArmId::TuicV5 => "tuic_v5",
            ArmId::ShadowTlsV3 => "shadowtls_v3",
            ArmId::AmneziaWgH1 => "amneziawg_h1",
            ArmId::AmneziaWgH2 => "amneziawg_h2",
            ArmId::AmneziaWgH3 => "amneziawg_h3",
            ArmId::AmneziaWgH4 => "amneziawg_h4",
            ArmId::AmneziaWgI1 => "amneziawg_i1",
            ArmId::AmneziaWgI2 => "amneziawg_i2",
            ArmId::AmneziaWgI3 => "amneziawg_i3",
            ArmId::AmneziaWgI4 => "amneziawg_i4",
            ArmId::AmneziaWgI5 => "amneziawg_i5",
            ArmId::WarpMasque => "warp_masque",
            ArmId::DesyncPreset => "desync_preset",
        }
    }

    #[allow(clippy::should_implement_trait)]
    pub fn from_str(s: &str) -> Option<ArmId> {
        ArmId::ALL.iter().copied().find(|a| a.as_str() == s)
    }

    pub fn index(self) -> usize {
        ArmId::ALL.iter().position(|a| *a == self).unwrap_or(0)
    }

    /// True for arms that depend on an installed, observable core. The runtime
    /// must confirm that the core is present before marking the arm healthy.
    pub fn needs_core(self) -> bool {
        !matches!(self, ArmId::DesyncPreset)
    }

    /// The real core adapter required by this arm, or `None` for the in-router
    /// desync preset. An arm is never selected until its adapter is available.
    pub fn core_kind(self) -> Option<CoreKind> {
        match self {
            ArmId::RealityVision | ArmId::Xhttp => Some(CoreKind::Xray),
            ArmId::Hysteria2Salamander | ArmId::TuicV5 | ArmId::ShadowTlsV3 => {
                Some(CoreKind::SingBox)
            }
            ArmId::AmneziaWgH1
            | ArmId::AmneziaWgH2
            | ArmId::AmneziaWgH3
            | ArmId::AmneziaWgH4
            | ArmId::AmneziaWgI1
            | ArmId::AmneziaWgI2
            | ArmId::AmneziaWgI3
            | ArmId::AmneziaWgI4
            | ArmId::AmneziaWgI5 => Some(CoreKind::AmneziaWg),
            ArmId::WarpMasque => Some(CoreKind::Warp),
            ArmId::DesyncPreset => None,
        }
    }
}

/// Minimal extension point for externally provided arms.
pub trait Arm {
    fn id(&self) -> ArmId;
    fn healthy(&self) -> bool;
    fn describe(&self) -> String;
}

/// Built-in descriptor used by the default registry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ArmInfo {
    pub id: ArmId,
    pub healthy: bool,
    /// Required core/helper, if any. Empty for in-router presets.
    pub core: &'static str,
}

impl ArmInfo {
    pub fn builtin(id: ArmId) -> Self {
        let core = match id {
            ArmId::RealityVision | ArmId::Xhttp => "xray",
            ArmId::Hysteria2Salamander | ArmId::TuicV5 | ArmId::ShadowTlsV3 => "sing-box",
            ArmId::AmneziaWgH1
            | ArmId::AmneziaWgH2
            | ArmId::AmneziaWgH3
            | ArmId::AmneziaWgH4
            | ArmId::AmneziaWgI1
            | ArmId::AmneziaWgI2
            | ArmId::AmneziaWgI3
            | ArmId::AmneziaWgI4
            | ArmId::AmneziaWgI5 => "amneziawg",
            ArmId::WarpMasque => "warp",
            ArmId::DesyncPreset => "",
        };
        ArmInfo {
            id,
            healthy: core.is_empty(),
            core,
        }
    }
}

impl Arm for ArmInfo {
    fn id(&self) -> ArmId {
        self.id
    }
    fn healthy(&self) -> bool {
        self.healthy
    }
    fn describe(&self) -> String {
        format!(
            "{} ({}{})",
            self.id.as_str(),
            if self.core.is_empty() {
                "builtin"
            } else {
                self.core
            },
            if self.healthy { "" } else { ", unavailable" }
        )
    }
}

pub fn arm_info_to_json(a: &ArmInfo) -> Value {
    let mut o = Value::obj();
    o.set("arm", Value::Str(a.id.as_str().to_string()));
    o.set("core", Value::Str(a.core.to_string()));
    o.set("healthy", Value::Bool(a.healthy));
    o
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn all_arms_round_trip_names() {
        for a in ArmId::ALL {
            assert_eq!(ArmId::from_str(a.as_str()), Some(a));
            assert!(a.index() < ArmId::ALL.len());
        }
        assert_eq!(ArmId::from_str("bogus"), None);
    }

    #[test]
    fn external_arms_start_unhealthy_until_core_confirmed() {
        let info = ArmInfo::builtin(ArmId::RealityVision);
        assert!(!info.healthy());
        let native = ArmInfo::builtin(ArmId::DesyncPreset);
        assert!(native.healthy());
    }

    #[test]
    fn arms_map_to_their_real_core_adapter() {
        use crate::core_adapter::CoreKind;
        assert_eq!(ArmId::RealityVision.core_kind(), Some(CoreKind::Xray));
        assert_eq!(ArmId::Xhttp.core_kind(), Some(CoreKind::Xray));
        assert_eq!(
            ArmId::Hysteria2Salamander.core_kind(),
            Some(CoreKind::SingBox)
        );
        assert_eq!(ArmId::AmneziaWgH1.core_kind(), Some(CoreKind::AmneziaWg));
        assert_eq!(ArmId::AmneziaWgI5.core_kind(), Some(CoreKind::AmneziaWg));
        assert_eq!(ArmId::WarpMasque.core_kind(), Some(CoreKind::Warp));
        assert_eq!(ArmId::DesyncPreset.core_kind(), None);
        for arm in ArmId::ALL {
            assert_eq!(arm.needs_core(), arm.core_kind().is_some());
        }
    }
}
