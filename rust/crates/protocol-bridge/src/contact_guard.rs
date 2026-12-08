//! Account-local proof for a contact edit; a verified read is not permission
//! to send again until the previous ambiguity is resolved.
use std::{
    collections::{HashMap, HashSet},
    time::{Duration, Instant},
};
use wechat_protocol::AccountLease;

const MAX_OPERATIONS: usize = 512;
const PROOF_TTL: Duration = Duration::from_secs(600);

struct Proof {
    peer: String,
    version: String,
    lease: AccountLease,
    expires: Instant,
}

struct Hold<T> {
    desired: T,
    intermediate: Option<T>,
}

pub(crate) struct Guard<T> {
    proof: Option<Proof>,
    operations: HashSet<String>,
    held: HashMap<String, Hold<T>>,
}

impl<T> Default for Guard<T> {
    fn default() -> Self {
        Self {
            proof: None,
            operations: HashSet::new(),
            held: HashMap::new(),
        }
    }
}

impl<T: PartialEq> Guard<T> {
    pub(crate) fn forget(&mut self) {
        self.proof = None;
    }

    pub(crate) fn observe(
        &mut self,
        peer: &str,
        version: &str,
        value: &T,
        lease: AccountLease,
        now: Instant,
    ) {
        self.forget();
        self.settle(peer, value);
        if !self.held.contains_key(peer) {
            self.proof = Some(Proof {
                peer: peer.into(),
                version: version.into(),
                lease,
                expires: now + PROOF_TTL,
            });
        }
    }

    pub(crate) fn admit(
        &mut self,
        peer: &str,
        version: &str,
        operation: &str,
        now: Instant,
    ) -> Result<AccountLease, &'static str> {
        if crate::text_send::client_id(operation.as_bytes()) == 0 {
            return Err("not_submitted");
        }
        if self.held.contains_key(peer) || self.operations.contains(operation) {
            return Err("needs_review");
        }
        let Some(proof) = self.proof.as_ref() else {
            return Err("not_submitted");
        };
        if proof.peer != peer
            || proof.version != version
            || now >= proof.expires
            || !proof.lease.current()
            || self.operations.len() >= MAX_OPERATIONS
        {
            return Err("not_submitted");
        }
        let proof = self.proof.take().ok_or("not_submitted")?;
        self.operations.insert(operation.into());
        Ok(proof.lease)
    }

    pub(crate) fn hold(&mut self, peer: String, desired: T, intermediate: Option<T>) {
        self.held.insert(
            peer,
            Hold {
                desired,
                intermediate,
            },
        );
        self.forget();
    }

    pub(crate) fn settle(&mut self, peer: &str, value: &T) {
        if self.held.get(peer).is_some_and(|wanted| {
            &wanted.desired == value || wanted.intermediate.as_ref() == Some(value)
        }) {
            self.held.remove(peer);
        }
    }

    pub(crate) fn is_held(&self, peer: &str) -> bool {
        self.held.contains_key(peer)
    }
}
