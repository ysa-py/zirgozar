//! Bounded change-point detection: per-signal CUSUM plus a small ADWIN-like
//! window comparison. Both keep fixed memory and never grow without bound.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChangeDirection {
    Up,
    Down,
}

#[derive(Debug, Clone)]
pub struct Cusum {
    pub threshold: f64,
    pub drift: f64,
    pos: f64,
    neg: f64,
}

impl Default for Cusum {
    fn default() -> Self {
        Cusum::new(5.0, 0.5)
    }
}

impl Cusum {
    pub fn new(threshold: f64, drift: f64) -> Self {
        Cusum {
            threshold: threshold.max(0.5),
            drift: drift.clamp(0.01, 2.0),
            pos: 0.0,
            neg: 0.0,
        }
    }

    /// Feed a value in `[-1, 1]`. Returns a change direction when a threshold is
    /// crossed, then resets both accumulators.
    pub fn update(&mut self, value: f64) -> Option<ChangeDirection> {
        if !value.is_finite() {
            return None;
        }
        let v = value.clamp(-1.0, 1.0);
        self.pos = (self.pos + v - self.drift).max(0.0);
        self.neg = (self.neg - v - self.drift).max(0.0);
        if self.pos > self.threshold {
            self.pos = 0.0;
            self.neg = 0.0;
            return Some(ChangeDirection::Up);
        }
        if self.neg > self.threshold {
            self.pos = 0.0;
            self.neg = 0.0;
            return Some(ChangeDirection::Down);
        }
        None
    }

    pub fn reset(&mut self) {
        self.pos = 0.0;
        self.neg = 0.0;
    }

    pub fn to_json(&self) -> crate::json::Value {
        let mut o = crate::json::Value::obj();
        o.set("threshold", crate::json::Value::Num(self.threshold));
        o.set("drift", crate::json::Value::Num(self.drift));
        o.set("pos", crate::json::Value::Num(self.pos));
        o.set("neg", crate::json::Value::Num(self.neg));
        o
    }

    pub fn from_json(v: &crate::json::Value) -> Option<Self> {
        let threshold = v.get("threshold")?.as_f64()?;
        let drift = v.get("drift")?.as_f64()?;
        let pos = v.get("pos")?.as_f64()?;
        let neg = v.get("neg")?.as_f64()?;
        if ![threshold, drift, pos, neg].iter().all(|x| x.is_finite()) || pos < 0.0 || neg < 0.0 {
            return None;
        }
        Some(Cusum {
            threshold: threshold.clamp(0.5, 100.0),
            drift: drift.clamp(0.01, 2.0),
            pos: pos.min(threshold + 2.0),
            neg: neg.min(threshold + 2.0),
        })
    }
}

/// ADWIN-lite: compare the means of the newest and previous sub-windows of a
/// bounded ring buffer. A change is reported when the gap exceeds `eps` and both
/// halves have at least `min_samples` samples.
#[derive(Debug, Clone)]
pub struct WindowChangeDetector {
    buf: Vec<f64>,
    capacity: usize,
    pub min_samples: usize,
    pub eps: f64,
}

impl WindowChangeDetector {
    pub fn new(capacity: usize, min_samples: usize, eps: f64) -> Self {
        let capacity = capacity.clamp(8, 256);
        WindowChangeDetector {
            buf: Vec::with_capacity(capacity),
            capacity,
            min_samples: min_samples.clamp(2, capacity / 2),
            eps: eps.clamp(0.05, 1.0),
        }
    }

    pub fn push(&mut self, value: f64) -> Option<ChangeDirection> {
        if !value.is_finite() {
            return None;
        }
        if self.buf.len() == self.capacity {
            self.buf.remove(0);
        }
        self.buf.push(value.clamp(-1.0, 1.0));
        if self.buf.len() < self.min_samples * 2 {
            return None;
        }
        let n = self.buf.len();
        let mid = n / 2;
        let old_mean = self.buf[..mid].iter().sum::<f64>() / mid as f64;
        let new_mean = self.buf[mid..].iter().sum::<f64>() / (n - mid) as f64;
        let diff = new_mean - old_mean;
        if diff > self.eps {
            self.buf.clear();
            Some(ChangeDirection::Up)
        } else if diff < -self.eps {
            self.buf.clear();
            Some(ChangeDirection::Down)
        } else {
            None
        }
    }

    pub fn len(&self) -> usize {
        self.buf.len()
    }

    pub fn is_empty(&self) -> bool {
        self.buf.is_empty()
    }

    pub fn clear(&mut self) {
        self.buf.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cusum_detects_shift() {
        // Threshold 6 with drift 0.5: 10 negative samples accumulate 5.0 (< 6).
        let mut c = Cusum::new(6.0, 0.5);
        for _ in 0..10 {
            assert_eq!(c.update(-1.0), None);
        }
        let mut seen = None;
        for _ in 0..20 {
            if let Some(d) = c.update(1.0) {
                seen = Some(d);
                break;
            }
        }
        assert_eq!(seen, Some(ChangeDirection::Up));
    }

    #[test]
    fn cusum_ignores_nan_and_stays_bounded() {
        let mut c = Cusum::new(4.0, 0.5);
        for _ in 0..100 {
            assert_eq!(c.update(f64::NAN), None);
        }
        assert_eq!(c.pos, 0.0);
        for _ in 0..3 {
            let _ = c.update(1.0);
        }
        assert!(c.pos <= 4.0 + 1.0);
    }

    #[test]
    fn window_detects_level_change_and_stays_bounded() {
        let mut d = WindowChangeDetector::new(16, 4, 0.5);
        for _ in 0..40 {
            d.push(-0.8);
        }
        assert!(d.len() <= 16);
        let mut found = false;
        for _ in 0..20 {
            if d.push(0.8).is_some() {
                found = true;
                break;
            }
        }
        assert!(found);
        assert!(d.len() <= 16);
    }
}
