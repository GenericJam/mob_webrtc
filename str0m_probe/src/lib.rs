//! Compile check for beads webrtc-a9t.2: str0m with the pure-Rust crypto
//! backend, built as a static library for the mobile targets.
use std::time::Instant;
use str0m::media::{Direction, MediaKind};
use str0m::Rtc;

/// Builds an offer with one audio m-line; returns the SDP length, or 0.
#[no_mangle]
pub extern "C" fn str0m_probe_offer_len() -> usize {
    let mut rtc = Rtc::builder().build(Instant::now());
    let mut change = rtc.sdp_api();
    change.add_media(MediaKind::Audio, Direction::SendRecv, None, None, None);
    match change.apply() {
        Some((offer, _pending)) => offer.to_sdp_string().len(),
        None => 0,
    }
}
