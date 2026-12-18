//! Network regime labels used by the classifier and the strategy selector.

use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Regime {
    Normal,
    SniTlsBlocking,
    UdpThrottlingOrBlocking,
    ActiveProbingAndIpReputation,
    WhitelistMode,
    Unknown,
}

impl Regime {
    /// Concrete regimes the classifier can output. `Unknown` is the abstain state.
    pub const CLASSES: [Regime; 5] = [
        Regime::Normal,
        Regime::SniTlsBlocking,
        Regime::UdpThrottlingOrBlocking,
        Regime::ActiveProbingAndIpReputation,
        Regime::WhitelistMode,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Regime::Normal => "Normal",
            Regime::SniTlsBlocking => "SniTlsBlocking",
            Regime::UdpThrottlingOrBlocking => "UdpThrottlingOrBlocking",
            Regime::ActiveProbingAndIpReputation => "ActiveProbingAndIpReputation",
            Regime::WhitelistMode => "WhitelistMode",
            Regime::Unknown => "Unknown",
        }
    }

    #[allow(clippy::should_implement_trait)]
    pub fn from_str(s: &str) -> Option<Regime> {
        match s {
            "Normal" => Some(Regime::Normal),
            "SniTlsBlocking" => Some(Regime::SniTlsBlocking),
            "UdpThrottlingOrBlocking" => Some(Regime::UdpThrottlingOrBlocking),
            "ActiveProbingAndIpReputation" => Some(Regime::ActiveProbingAndIpReputation),
            "WhitelistMode" => Some(Regime::WhitelistMode),
            "Unknown" => Some(Regime::Unknown),
            _ => None,
        }
    }

    pub fn index(self) -> usize {
        match self {
            Regime::Normal => 0,
            Regime::SniTlsBlocking => 1,
            Regime::UdpThrottlingOrBlocking => 2,
            Regime::ActiveProbingAndIpReputation => 3,
            Regime::WhitelistMode => 4,
            Regime::Unknown => 5,
        }
    }
}

impl fmt::Display for Regime {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}
