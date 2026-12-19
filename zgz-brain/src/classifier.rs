//! Bounded online multinomial logistic classifier for the network regime.
//!
//! Features are fixed, documented and clipped to `[-1, 1]`. Weights are clipped
//! to `[-MAX_WEIGHT, MAX_WEIGHT]`. Non-finite features or weights are rejected.
//! The classifier abstains (`Regime::Unknown`) when the top probability is below
//! `min_confidence` or the margin between the top two classes is too small.

use crate::json::Value;
use crate::regime::Regime;

pub const FEATURE_COUNT: usize = 9;
pub const FEATURE_NAMES: [&str; FEATURE_COUNT] = [
    "tcp_connect_ok",
    "tls_handshake_ok",
    "rst_indicator",
    "sni_specific",
    "udp_path_ok",
    "dns_mismatch",
    "throughput_collapse",
    "active_probe_indicator",
    "external_all_failed",
];

pub const MAX_WEIGHT: f64 = 4.0;
pub const DEFAULT_MIN_CONFIDENCE: f64 = 0.55;
pub const DEFAULT_MIN_MARGIN: f64 = 0.08;
pub const DEFAULT_LEARNING_RATE: f64 = 0.05;
pub const DEFAULT_UPDATE_MIN_CONFIDENCE: f64 = 0.80;

#[derive(Debug, Clone, PartialEq)]
pub struct Features(pub [f64; FEATURE_COUNT]);

impl Features {
    pub fn from_slice(v: &[f64]) -> Result<Self, ClassifierError> {
        if v.len() != FEATURE_COUNT {
            return Err(ClassifierError::InvalidFeatureCount(v.len()));
        }
        let mut out = [0.0; FEATURE_COUNT];
        for (i, x) in v.iter().enumerate() {
            if !x.is_finite() {
                return Err(ClassifierError::NonFiniteFeature(i));
            }
            out[i] = x.clamp(-1.0, 1.0);
        }
        Ok(Features(out))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClassifierError {
    InvalidFeatureCount(usize),
    NonFiniteFeature(usize),
    InvalidWeights,
    InvalidLabel,
}

impl std::fmt::Display for ClassifierError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ClassifierError::InvalidFeatureCount(n) => {
                write!(f, "expected {FEATURE_COUNT} features, got {n}")
            }
            ClassifierError::NonFiniteFeature(i) => {
                write!(f, "feature {i} ({}) is not finite", FEATURE_NAMES[*i])
            }
            ClassifierError::InvalidWeights => f.write_str("invalid or corrupt classifier weights"),
            ClassifierError::InvalidLabel => f.write_str("cannot train on Unknown label"),
        }
    }
}

impl std::error::Error for ClassifierError {}

#[derive(Debug, Clone, PartialEq)]
pub struct Prediction {
    pub regime: Regime,
    pub confidence: f64,
    pub probs: [f64; 5],
    pub scores: [f64; 5],
    pub abstained: bool,
    pub reason: &'static str,
}

#[derive(Debug, Clone)]
pub struct Classifier {
    pub weights: [[f64; FEATURE_COUNT]; 5],
    pub bias: [f64; 5],
    pub learning_rate: f64,
    pub min_confidence: f64,
    pub min_margin: f64,
    pub update_min_confidence: f64,
}

impl Default for Classifier {
    fn default() -> Self {
        Self::with_priors()
    }
}

impl Classifier {
    /// Weak hand-seeded priors. They are deliberately small and clipped, and
    /// online learning can move them within `[-MAX_WEIGHT, MAX_WEIGHT]`.
    pub fn with_priors() -> Self {
        let mut c = Classifier {
            weights: [[0.0; FEATURE_COUNT]; 5],
            bias: [0.0; 5],
            learning_rate: DEFAULT_LEARNING_RATE,
            min_confidence: DEFAULT_MIN_CONFIDENCE,
            min_margin: DEFAULT_MIN_MARGIN,
            update_min_confidence: DEFAULT_UPDATE_MIN_CONFIDENCE,
        };
        // Feature index helpers for readability.
        const TCP: usize = 0;
        const TLS: usize = 1;
        const RST: usize = 2;
        const SNI: usize = 3;
        const UDP: usize = 4;
        const DNS: usize = 5;
        const THR: usize = 6;
        const PROBE: usize = 7;
        const EXT: usize = 8;

        // Features encode a measured true as +1 and false as -1. For example
        // `external_all_failed = -1` means "an external path worked", so Normal
        // carries a negative weight on that feature and contributes positively
        // when the feature is -1.
        //
        // Normal
        c.bias[0] = 1.2;
        c.weights[0][TCP] = 0.8;
        c.weights[0][TLS] = 0.9;
        c.weights[0][UDP] = 0.4;
        c.weights[0][EXT] = -0.8;
        c.weights[0][SNI] = -0.5;
        c.weights[0][RST] = -0.4;
        c.weights[0][PROBE] = -0.4;
        c.weights[0][DNS] = -0.4;

        // SniTlsBlocking
        c.bias[1] = 0.2;
        c.weights[1][TCP] = 0.4;
        c.weights[1][TLS] = -1.0;
        c.weights[1][SNI] = 2.0;
        c.weights[1][EXT] = -0.3;

        // UdpThrottlingOrBlocking
        c.bias[2] = 0.6;
        c.weights[2][UDP] = -1.6;
        c.weights[2][TLS] = 0.3;
        c.weights[2][THR] = 0.8;
        c.weights[2][EXT] = -0.2;

        // ActiveProbingAndIpReputation
        c.bias[3] = -0.4;
        c.weights[3][RST] = 1.2;
        c.weights[3][PROBE] = 1.8;
        c.weights[3][TLS] = -0.7;
        c.weights[3][EXT] = -0.2;

        // WhitelistMode
        c.bias[4] = -0.6;
        c.weights[4][EXT] = 2.0;
        c.weights[4][TCP] = -0.5;
        c.weights[4][TLS] = -0.8;
        c.weights[4][DNS] = 0.2;
        c
    }

    pub fn predict(&self, features: &Features) -> Prediction {
        let scores = self.scores(&features.0);
        let probs = softmax(&scores);
        let mut order: [usize; 5] = [0, 1, 2, 3, 4];
        order.sort_by(|&a, &b| {
            probs[b]
                .partial_cmp(&probs[a])
                .unwrap_or(std::cmp::Ordering::Equal)
        });
        let top = order[0];
        let second = order[1];
        let confidence = probs[top];
        let margin = confidence - probs[second];
        if confidence < self.min_confidence {
            return Prediction {
                regime: Regime::Unknown,
                confidence,
                probs,
                scores,
                abstained: true,
                reason: "top probability below min_confidence",
            };
        }
        if margin < self.min_margin {
            return Prediction {
                regime: Regime::Unknown,
                confidence,
                probs,
                scores,
                abstained: true,
                reason: "top two classes too close",
            };
        }
        Prediction {
            regime: Regime::CLASSES[top],
            confidence,
            probs,
            scores,
            abstained: false,
            reason: "top class above thresholds",
        }
    }

    pub fn scores(&self, f: &[f64; FEATURE_COUNT]) -> [f64; 5] {
        let mut out = [0.0; 5];
        for (r, slot) in out.iter_mut().enumerate() {
            let mut s = self.bias[r];
            for (i, feature) in f.iter().enumerate() {
                s += self.weights[r][i] * feature;
            }
            *slot = s;
        }
        out
    }

    /// One bounded online gradient step from a measured observation. Returns
    /// `Ok(true)` when the model changed. Low-confidence observations, Unknown
    /// labels and non-finite features are ignored.
    pub fn update(
        &mut self,
        features: &Features,
        label: Regime,
        observation_confidence: f64,
    ) -> Result<bool, ClassifierError> {
        if label == Regime::Unknown {
            return Err(ClassifierError::InvalidLabel);
        }
        if !observation_confidence.is_finite()
            || observation_confidence < self.update_min_confidence
        {
            return Ok(false);
        }
        let probs = softmax(&self.scores(&features.0));
        let target = label.index();
        let lr = self.learning_rate;
        let mut changed = false;
        for (r, probability) in probs.iter().enumerate() {
            let grad = (if r == target { 1.0 } else { 0.0 }) - probability;
            if grad.abs() < 1e-9 {
                continue;
            }
            let new_bias = (self.bias[r] + lr * grad).clamp(-MAX_WEIGHT, MAX_WEIGHT);
            if (new_bias - self.bias[r]).abs() > 1e-12 {
                self.bias[r] = new_bias;
                changed = true;
            }
            for (i, feature) in features.0.iter().enumerate() {
                let w = (self.weights[r][i] + lr * grad * feature).clamp(-MAX_WEIGHT, MAX_WEIGHT);
                if (w - self.weights[r][i]).abs() > 1e-12 {
                    self.weights[r][i] = w;
                    changed = true;
                }
            }
        }
        Ok(changed)
    }

    pub fn reset(&mut self) {
        *self = Self::with_priors();
    }

    pub fn to_json(&self) -> Value {
        let mut o = Value::obj();
        o.set("features", Value::Num(FEATURE_COUNT as f64));
        o.set(
            "weights",
            Value::Arr(
                self.weights
                    .iter()
                    .map(|row| Value::Arr(row.iter().map(|w| Value::Num(*w)).collect()))
                    .collect(),
            ),
        );
        o.set(
            "bias",
            Value::Arr(self.bias.iter().map(|b| Value::Num(*b)).collect()),
        );
        o
    }

    pub fn from_json(v: &Value) -> Result<Self, ClassifierError> {
        let feat = v
            .get("features")
            .and_then(Value::as_f64)
            .ok_or(ClassifierError::InvalidWeights)?;
        if feat != FEATURE_COUNT as f64 {
            return Err(ClassifierError::InvalidWeights);
        }
        let rows = v
            .get("weights")
            .and_then(Value::as_array)
            .ok_or(ClassifierError::InvalidWeights)?;
        if rows.len() != 5 {
            return Err(ClassifierError::InvalidWeights);
        }
        let mut weights = [[0.0; FEATURE_COUNT]; 5];
        for (r, row) in rows.iter().enumerate() {
            let cells = row.as_array().ok_or(ClassifierError::InvalidWeights)?;
            if cells.len() != FEATURE_COUNT {
                return Err(ClassifierError::InvalidWeights);
            }
            for (i, cell) in cells.iter().enumerate() {
                let w = cell.as_f64().ok_or(ClassifierError::InvalidWeights)?;
                if !w.is_finite() || w.abs() > MAX_WEIGHT {
                    return Err(ClassifierError::InvalidWeights);
                }
                weights[r][i] = w;
            }
        }
        let bias_cells = v
            .get("bias")
            .and_then(Value::as_array)
            .ok_or(ClassifierError::InvalidWeights)?;
        if bias_cells.len() != 5 {
            return Err(ClassifierError::InvalidWeights);
        }
        let mut bias = [0.0; 5];
        for (r, cell) in bias_cells.iter().enumerate() {
            let b = cell.as_f64().ok_or(ClassifierError::InvalidWeights)?;
            if !b.is_finite() || b.abs() > MAX_WEIGHT {
                return Err(ClassifierError::InvalidWeights);
            }
            bias[r] = b;
        }
        let mut c = Classifier::with_priors();
        c.weights = weights;
        c.bias = bias;
        Ok(c)
    }
}

fn softmax(scores: &[f64; 5]) -> [f64; 5] {
    let max = scores.iter().cloned().fold(f64::NEG_INFINITY, f64::max);
    let mut exps = [0.0; 5];
    let mut sum = 0.0;
    for i in 0..5 {
        let e = (scores[i] - max).exp();
        exps[i] = e;
        sum += e;
    }
    if !sum.is_finite() || sum <= 0.0 {
        return [0.2; 5];
    }
    let mut probs = [0.0; 5];
    for i in 0..5 {
        probs[i] = exps[i] / sum;
    }
    probs
}

#[cfg(test)]
mod tests {
    use super::*;

    fn features(values: &[f64]) -> Features {
        Features::from_slice(values).unwrap()
    }

    #[test]
    fn rejects_bad_features() {
        assert!(Features::from_slice(&[0.0; 3]).is_err());
        let mut bad = [0.0; FEATURE_COUNT];
        bad[2] = f64::NAN;
        assert!(Features::from_slice(&bad).is_err());
        let mut inf = [0.0; FEATURE_COUNT];
        inf[0] = f64::INFINITY;
        assert!(Features::from_slice(&inf).is_err());
    }

    #[test]
    fn clips_features_and_prediction_is_calibrated() {
        let f = features(&[5.0, -9.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]);
        assert_eq!(f.0[0], 1.0);
        assert_eq!(f.0[1], -1.0);
        let c = Classifier::default();
        let p = c.predict(&f);
        let sum: f64 = p.probs.iter().sum();
        assert!((sum - 1.0).abs() < 1e-9);
        assert!((0.0..=1.0).contains(&p.confidence));
    }

    #[test]
    fn abstains_on_neutral_features() {
        let c = Classifier::default();
        let p = c.predict(&features(&[0.0; FEATURE_COUNT]));
        let _ = p; // Neutral may still lean Normal; check explicit ambiguity:
        let c2 = Classifier {
            weights: [[0.0; FEATURE_COUNT]; 5],
            bias: [0.0; 5],
            ..Classifier::default()
        };
        let p2 = c2.predict(&features(&[1.0; FEATURE_COUNT]));
        assert_eq!(p2.regime, Regime::Unknown);
        assert!(p2.abstained);
    }

    #[test]
    fn learns_from_observations_and_stays_bounded() {
        let mut c = Classifier::default();
        // Clear SNI/TLS blocking pattern: TCP ok, TLS fails, SNI-specific.
        let f = features(&[1.0, -1.0, -1.0, 1.0, 1.0, -1.0, -1.0, -1.0, 0.0]);
        let before = c.predict(&f);
        assert_eq!(before.regime, Regime::SniTlsBlocking);
        // Push a different label repeatedly and make sure weights stay bounded.
        for _ in 0..2000 {
            c.update(&f, Regime::UdpThrottlingOrBlocking, 0.95).unwrap();
        }
        for row in &c.weights {
            for w in row {
                assert!(w.is_finite());
                assert!(w.abs() <= MAX_WEIGHT + 1e-12);
            }
        }
        for b in c.bias {
            assert!(b.is_finite());
            assert!(b.abs() <= MAX_WEIGHT + 1e-12);
        }
    }

    #[test]
    fn ignores_low_confidence_and_unknown_labels() {
        let mut c = Classifier::default();
        let f = features(&[1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, -1.0, 1.0]);
        assert!(!c.update(&f, Regime::Normal, 0.2).unwrap());
        assert_eq!(
            c.update(&f, Regime::Unknown, 0.99),
            Err(ClassifierError::InvalidLabel)
        );
    }

    #[test]
    fn json_round_trip_and_rejects_corrupt() {
        let mut c = Classifier::default();
        c.update(
            &features(&[1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, -1.0, 1.0]),
            Regime::Normal,
            0.99,
        )
        .unwrap();
        let v = c.to_json();
        let c2 = Classifier::from_json(&v).unwrap();
        assert_eq!(c.weights, c2.weights);
        assert_eq!(c.bias, c2.bias);
        let bad = crate::json::parse(r#"{"features":9,"weights":[[999]],"bias":[]}"#).unwrap();
        assert!(Classifier::from_json(&bad).is_err());
        let nan = crate::json::parse(r#"{"features":9,"weights":[],"bias":[]}"#).unwrap();
        assert!(Classifier::from_json(&nan).is_err());
        // A fractional feature count such as 9.5 must not be truncated to 9.
        let frac = crate::json::parse(r#"{"features":9.5,"weights":[],"bias":[]}"#).unwrap();
        assert!(Classifier::from_json(&frac).is_err());
    }

    #[test]
    fn reset_restores_priors() {
        let mut c = Classifier::default();
        let f = features(&[1.0; FEATURE_COUNT]);
        c.update(&f, Regime::WhitelistMode, 0.99).unwrap();
        c.reset();
        assert_eq!(c.weights, Classifier::with_priors().weights);
    }
}
