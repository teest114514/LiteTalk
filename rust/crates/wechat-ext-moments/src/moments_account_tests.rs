use crate::*;
use wechat_protocol::{protobuf as p, wire, AccountState, AuthSnapshot, DeviceProfile};

fn fixture_state() -> AccountState {
    AccountState {
        schema: 1,
        device: DeviceProfile {
            device_id: vec![b'A'; 16],
            device_type: "synthetic-device".into(),
            client_version: -227271398,
        },
        uin: 1,
        own_username: "wxid_self".into(),
        cookie: vec![],
        session_key: vec![1; 16],
        request_key: vec![2; 24],
        response_key: vec![3; 24],
        auto_auth_key: vec![],
        key_info: vec![],
        database_password: vec![],
        auth_snapshot: AuthSnapshot::default(),
        long_host: "long.weixin.qq.com".into(),
        short_host: "szshort.weixin.qq.com".into(),
    }
}

fn sns_key(pairs: &[(u64, u64)]) -> Vec<u8> {
    let mut fields = vec![p::uint(1, pairs.len() as u64)];
    fields.extend(pairs.iter().map(|&(key, value)| {
        p::bytes(
            2,
            &p::message(&[p::uint(1, key), p::uint(2, value)]).unwrap(),
        )
    }));
    p::message(&fields).unwrap()
}

#[test]
fn moments_sync_builder_distinguishes_bootstrap_sentinel_and_owned_cursor() {
    let state = fixture_state();
    for (key, expected) in [(vec![], vec![]), (sns_key(&[(7, 11)]), sns_key(&[(7, 11)]))] {
        let fields = p::decode(&moments_sync_request(&state, &key).unwrap()).unwrap();
        assert_eq!(p::scalar(&fields, 2).unwrap(), 0x100);
        assert_eq!(p::unbuffer(p::data(&fields, 3).unwrap()).unwrap(), expected);
        assert_eq!(
            p::data(&fields, 1).unwrap(),
            wire::base_request(&state.device, state.uin, 0).unwrap()
        );
    }
    assert!(moments_sync_request(&state, &vec![0; 65537]).is_err());
}

#[test]
fn moments_sync_key_merge_keeps_untouched_pairs_unsigned_max_and_order() {
    let old = sns_key(&[(9, u32::MAX.into()), (1, 8)]);
    let delta = sns_key(&[(9, 2), (4, 12), (1, 10)]);
    assert_eq!(
        merge_moments_sync_key(&old, &delta).unwrap(),
        sns_key(&[(1, 10), (4, 12), (9, u32::MAX.into())])
    );
    assert_eq!(merge_moments_sync_key(&old, &[]).unwrap(), old);
    assert_eq!(merge_moments_sync_key(&[], &delta).unwrap(), delta);
    assert!(merge_moments_sync_key(&[], &[]).unwrap().is_empty());
}
