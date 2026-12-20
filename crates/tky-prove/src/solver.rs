use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

/// Exact rational number for overflow-safe Fourier-Motzkin elimination.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rat {
    pub num: i128,
    pub den: i128, // always > 0
}

fn gcd(a: i128, b: i128) -> i128 {
    let mut x = a.abs();
    let mut y = b.abs();
    while y != 0 {
        let t = x % y;
        x = y;
        y = t;
    }
    if x == 0 { 1 } else { x }
}

impl Rat {
    pub fn from_int(n: i128) -> Self {
        Self { num: n, den: 1 }
    }

    pub fn new(num: i128, den: i128) -> Self {
        assert!(den != 0);
        let (n, d) = if den < 0 { (-num, -den) } else { (num, den) };
        let g = gcd(n, d);
        Self { num: n / g, den: d / g }
    }

    pub fn is_zero(&self) -> bool {
        self.num == 0
    }

    pub fn floor_i64(self) -> i64 {
        let q = self.num.div_euclid(self.den);
        q.clamp(i64::MIN as i128, i64::MAX as i128) as i64
    }

    pub fn ceil_i64(self) -> i64 {
        let q = if self.num % self.den == 0 {
            self.num / self.den
        } else {
            self.num.div_euclid(self.den) + 1
        };
        q.clamp(i64::MIN as i128, i64::MAX as i128) as i64
    }
}

impl std::ops::Add for Rat {
    type Output = Self;
    fn add(self, rhs: Self) -> Self {
        Self::new(self.num * rhs.den + rhs.num * self.den, self.den * rhs.den)
    }
}

impl std::ops::Sub for Rat {
    type Output = Self;
    fn sub(self, rhs: Self) -> Self {
        Self::new(self.num * rhs.den - rhs.num * self.den, self.den * rhs.den)
    }
}

impl std::ops::Mul for Rat {
    type Output = Self;
    fn mul(self, rhs: Self) -> Self {
        Self::new(self.num * rhs.num, self.den * rhs.den)
    }
}

impl std::ops::Div for Rat {
    type Output = Self;
    fn div(self, rhs: Self) -> Self {
        Self::new(self.num * rhs.den, self.den * rhs.num)
    }
}

impl std::ops::Neg for Rat {
    type Output = Self;
    fn neg(self) -> Self {
        Self { num: -self.num, den: self.den }
    }
}

impl PartialOrd for Rat {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for Rat {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        (self.num * other.den).cmp(&(other.num * self.den))
    }
}

/// Linear expression: `constant + sum(coeff * var)`.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct LinExpr {
    pub coeffs: BTreeMap<String, i64>,
    pub constant: i64,
}

impl LinExpr {
    pub fn constant(c: i64) -> Self {
        Self { coeffs: BTreeMap::new(), constant: c }
    }

    pub fn var(name: impl Into<String>) -> Self {
        let mut coeffs = BTreeMap::new();
        coeffs.insert(name.into(), 1);
        Self { coeffs, constant: 0 }
    }

    pub fn add(&self, other: &Self) -> Self {
        let mut coeffs = self.coeffs.clone();
        for (k, &v) in &other.coeffs {
            let entry = coeffs.entry(k.clone()).or_insert(0);
            *entry += v;
            if *entry == 0 {
                coeffs.remove(k);
            }
        }
        Self { coeffs, constant: self.constant.saturating_add(other.constant) }
    }

    pub fn sub(&self, other: &Self) -> Self {
        self.add(&other.scale(-1))
    }

    pub fn scale(&self, factor: i64) -> Self {
        if factor == 0 {
            return Self::constant(0);
        }
        let coeffs = self
            .coeffs
            .iter()
            .map(|(k, &v)| (k.clone(), v.saturating_mul(factor)))
            .collect();
        Self { coeffs, constant: self.constant.saturating_mul(factor) }
    }

    pub fn substitute(&self, var: &str, replacement: &LinExpr) -> Self {
        if let Some(&c) = self.coeffs.get(var) {
            let mut rest = self.clone();
            rest.coeffs.remove(var);
            rest.add(&replacement.scale(c))
        } else {
            self.clone()
        }
    }

    pub fn eval(&self, model: &BTreeMap<String, i64>) -> i128 {
        let mut total = self.constant as i128;
        for (k, &c) in &self.coeffs {
            let v = *model.get(k).unwrap_or(&0) as i128;
            total += (c as i128) * v;
        }
        total
    }
}

/// Linear integer inequality `lhs <= 0`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinIneq {
    pub lhs: LinExpr,
}

impl LinIneq {
    /// `a <= b` <=> `a - b <= 0`
    pub fn le(a: &LinExpr, b: &LinExpr) -> Self {
        Self { lhs: a.sub(b) }
    }

    /// `a < b` (integers) <=> `a - b + 1 <= 0`
    pub fn lt(a: &LinExpr, b: &LinExpr) -> Self {
        Self { lhs: a.sub(b).add(&LinExpr::constant(1)) }
    }

    /// `a >= b` <=> `b - a <= 0`
    pub fn ge(a: &LinExpr, b: &LinExpr) -> Self {
        Self { lhs: b.sub(a) }
    }

    /// `a > b` (integers) <=> `b - a + 1 <= 0`
    pub fn gt(a: &LinExpr, b: &LinExpr) -> Self {
        Self { lhs: b.sub(a).add(&LinExpr::constant(1)) }
    }

    /// Negation of `lhs <= 0` over integers is `lhs >= 1` <=> `-lhs + 1 <= 0`.
    pub fn negate(&self) -> Self {
        Self { lhs: self.lhs.scale(-1).add(&LinExpr::constant(1)) }
    }

    pub fn substitute(&self, var: &str, replacement: &LinExpr) -> Self {
        Self { lhs: self.lhs.substitute(var, replacement) }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Formula {
    True,
    False,
    Atom(LinIneq),
    And(Vec<Formula>),
    Or(Vec<Formula>),
    Not(Box<Formula>),
}

impl Formula {
    pub fn eq(a: &LinExpr, b: &LinExpr) -> Self {
        Formula::And(vec![Formula::Atom(LinIneq::le(a, b)), Formula::Atom(LinIneq::ge(a, b))])
    }

    pub fn neq(a: &LinExpr, b: &LinExpr) -> Self {
        Formula::Or(vec![Formula::Atom(LinIneq::lt(a, b)), Formula::Atom(LinIneq::gt(a, b))])
    }

    pub fn substitute(&self, var: &str, replacement: &LinExpr) -> Self {
        match self {
            Formula::True => Formula::True,
            Formula::False => Formula::False,
            Formula::Atom(ineq) => Formula::Atom(ineq.substitute(var, replacement)),
            Formula::And(fs) => Formula::And(fs.iter().map(|f| f.substitute(var, replacement)).collect()),
            Formula::Or(fs) => Formula::Or(fs.iter().map(|f| f.substitute(var, replacement)).collect()),
            Formula::Not(f) => Formula::Not(Box::new(f.substitute(var, replacement))),
        }
    }
}

/// Convert formula to DNF (disjunction of conjunctions of linear inequalities).
fn to_dnf(f: &Formula, negated: bool) -> Vec<Vec<LinIneq>> {
    match (f, negated) {
        (Formula::True, false) | (Formula::False, true) => vec![vec![]],
        (Formula::False, false) | (Formula::True, true) => vec![],
        (Formula::Atom(ineq), false) => vec![vec![ineq.clone()]],
        (Formula::Atom(ineq), true) => vec![vec![ineq.negate()]],
        (Formula::Not(inner), neg) => to_dnf(inner, !neg),
        (Formula::And(fs), false) | (Formula::Or(fs), true) => {
            let mut acc: Vec<Vec<LinIneq>> = vec![vec![]];
            for sub in fs {
                let sub_dnf = to_dnf(sub, negated);
                let mut next = Vec::new();
                for a in &acc {
                    for b in &sub_dnf {
                        let mut combined = a.clone();
                        combined.extend(b.iter().cloned());
                        next.push(combined);
                    }
                }
                acc = next;
                if acc.is_empty() {
                    break;
                }
            }
            acc
        }
        (Formula::Or(fs), false) | (Formula::And(fs), true) => {
            let mut out = Vec::new();
            for sub in fs {
                out.extend(to_dnf(sub, negated));
            }
            out
        }
    }
}

/// Internal rational inequality: `constant + sum(c_i * x_i) <= 0`
#[derive(Debug, Clone)]
struct RatIneq {
    coeffs: BTreeMap<String, Rat>,
    constant: Rat,
}

impl RatIneq {
    fn from_lin(ineq: &LinIneq) -> Self {
        let coeffs = ineq
            .lhs
            .coeffs
            .iter()
            .filter(|(_, &c)| c != 0)
            .map(|(k, &c)| (k.clone(), Rat::from_int(c as i128)))
            .collect();
        Self {
            coeffs,
            constant: Rat::from_int(ineq.lhs.constant as i128),
        }
    }

    fn eval_without(&self, skip: &str, model: &BTreeMap<String, i64>) -> Rat {
        let mut total = self.constant;
        for (k, &c) in &self.coeffs {
            if k == skip {
                continue;
            }
            let v = Rat::from_int(*model.get(k).unwrap_or(&0) as i128);
            total = total + (c * v);
        }
        total
    }
}

/// Fourier-Motzkin elimination over exact rationals + integer witness extraction with bounded branch-and-bound.
pub fn check_sat_conjunction(ineqs: &[LinIneq]) -> Option<BTreeMap<String, i64>> {
    check_sat_bnb(ineqs, 0)
}

fn check_sat_bnb(ineqs: &[LinIneq], depth: usize) -> Option<BTreeMap<String, i64>> {
    let mut vars: BTreeSet<String> = BTreeSet::new();
    let mut current: Vec<RatIneq> = Vec::with_capacity(ineqs.len());
    for ineq in ineqs {
        let r = RatIneq::from_lin(ineq);
        if r.coeffs.is_empty() {
            if r.constant > Rat::from_int(0) {
                return None; // immediate contradiction: c <= 0 with c > 0
            }
            continue;
        }
        for k in r.coeffs.keys() {
            vars.insert(k.clone());
        }
        current.push(r);
    }

    let var_order: Vec<String> = vars.into_iter().collect();
    // Save constraints involving each eliminated variable for back-substitution
    let mut eliminated_layers: Vec<(String, Vec<RatIneq>)> = Vec::new();

    for v in &var_order {
        let mut pos: Vec<RatIneq> = Vec::new(); // c > 0 => v <= -(rest)/c
        let mut neg: Vec<RatIneq> = Vec::new(); // c < 0 => v >= -(rest)/c
        let mut zero: Vec<RatIneq> = Vec::new();

        for ineq in current {
            match ineq.coeffs.get(v).copied() {
                Some(c) if c > Rat::from_int(0) => pos.push(ineq),
                Some(c) if c < Rat::from_int(0) => neg.push(ineq),
                _ => zero.push(ineq),
            }
        }

        let mut layer = Vec::with_capacity(pos.len() + neg.len());
        layer.extend(pos.iter().cloned());
        layer.extend(neg.iter().cloned());
        eliminated_layers.push((v.clone(), layer));

        // Combine each lower bound (neg) with each upper bound (pos)
        for p in &pos {
            let cp = p.coeffs[v]; // > 0
            for n in &neg {
                let cn = n.coeffs[v]; // < 0
                let scale_p = -cn; // > 0
                let scale_n = cp; // > 0
                let mut new_coeffs: BTreeMap<String, Rat> = BTreeMap::new();
                for (k, &c) in &p.coeffs {
                    if k == v { continue; }
                    let val = c * scale_p;
                    if !val.is_zero() {
                        new_coeffs.insert(k.clone(), val);
                    }
                }
                for (k, &c) in &n.coeffs {
                    if k == v { continue; }
                    let add_val = c * scale_n;
                    let entry = new_coeffs.entry(k.clone()).or_insert(Rat::from_int(0));
                    *entry = *entry + add_val;
                    if entry.is_zero() {
                        new_coeffs.remove(k);
                    }
                }
                let new_const = (p.constant * scale_p) + (n.constant * scale_n);
                if new_coeffs.is_empty() {
                    if new_const > Rat::from_int(0) {
                        return None; // UNSAT!
                    }
                } else {
                    zero.push(RatIneq { coeffs: new_coeffs, constant: new_const });
                }
            }
        }
        current = zero;
    }

    // Back-substitute in reverse elimination order to find a concrete integer model!
    let mut model: BTreeMap<String, i64> = BTreeMap::new();
    for (v, layer) in eliminated_layers.into_iter().rev() {
        let mut lo: Option<Rat> = None;
        let mut hi: Option<Rat> = None;
        for ineq in &layer {
            let c = ineq.coeffs[&v];
            let rest = ineq.eval_without(&v, &model);
            // c * v + rest <= 0
            let bound = (-rest) / c;
            if c > Rat::from_int(0) {
                // v <= bound
                hi = Some(match hi {
                    Some(cur) => cur.min(bound),
                    None => bound,
                });
            } else {
                // c < 0 => v >= bound
                lo = Some(match lo {
                    Some(cur) => cur.max(bound),
                    None => bound,
                });
            }
        }

        let lo_i = lo.map(|r| r.ceil_i64());
        let hi_i = hi.map(|r| r.floor_i64());
        let val = match (lo_i, hi_i) {
            (Some(l), Some(h)) => {
                if l <= h {
                    if l <= 0 && 0 <= h { 0 } else { l }
                } else {
                    // Rational slice has no integer point -> branch-and-bound on v <= h or v >= l!
                    if depth < 16 {
                        let mut left = ineqs.to_vec();
                        left.push(LinIneq::le(&LinExpr::var(&v), &LinExpr::constant(h)));
                        if let Some(m) = check_sat_bnb(&left, depth + 1) {
                            return Some(m);
                        }
                        let mut right = ineqs.to_vec();
                        right.push(LinIneq::ge(&LinExpr::var(&v), &LinExpr::constant(l)));
                        return check_sat_bnb(&right, depth + 1);
                    }
                    return None;
                }
            }
            (Some(l), None) => if l <= 0 { 0 } else { l },
            (None, Some(h)) => if h >= 0 { 0 } else { h },
            (None, None) => 0,
        };
        model.insert(v, val);
    }

    // Double-check integer model satisfies all original inequalities
    for ineq in ineqs {
        if ineq.lhs.eval(&model) > 0 {
            return None;
        }
    }
    Some(model)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProveOutcome {
    Proved,
    Counterexample(BTreeMap<String, i64>),
}

impl fmt::Display for ProveOutcome {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ProveOutcome::Proved => write!(f, "PROVED"),
            ProveOutcome::Counterexample(m) => {
                let parts: Vec<String> = m.iter().map(|(k, v)| format!("{} = {}", k, v)).collect();
                write!(f, "COUNTEREXAMPLE ({})", parts.join(", "))
            }
        }
    }
}

/// Prove `hypotheses => goal` by checking unsatisfiability of `And(hypotheses) ∧ Not(goal)`.
pub fn prove_entailment(hypotheses: &[Formula], goal: &Formula) -> ProveOutcome {
    let mut conj = hypotheses.to_vec();
    conj.push(Formula::Not(Box::new(goal.clone())));
    let query = Formula::And(conj);
    let dnf = to_dnf(&query, false);
    for branch in dnf {
        if let Some(model) = check_sat_conjunction(&branch) {
            return ProveOutcome::Counterexample(model);
        }
    }
    ProveOutcome::Proved
}
