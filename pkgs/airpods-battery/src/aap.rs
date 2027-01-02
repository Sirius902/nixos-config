pub const AAP_UUID: &str = "74ec2172-0bad-4d01-8f77-997b2be0722a";
pub const AAP_PSM: u16 = 0x1001;

pub const HANDSHAKE: [u8; 16] = [
    0x00, 0x00, 0x04, 0x00, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
];
pub const HANDSHAKE_ACK_PREFIX: [u8; 4] = [0x01, 0x00, 0x04, 0x00];
pub const SET_SPECIFIC_FEATURES: [u8; 14] = [
    0x04, 0x00, 0x04, 0x00, 0x4d, 0x00, 0xd7, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
];
pub const FEATURES_ACK_PREFIX: [u8; 6] = [0x04, 0x00, 0x04, 0x00, 0x2b, 0x00];
pub const REQUEST_NOTIFICATIONS: [u8; 11] = [
    0x04, 0x00, 0x04, 0x00, 0x0f, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff,
];
pub const BATTERY_STATUS_PREFIX: [u8; 6] = [0x04, 0x00, 0x04, 0x00, 0x04, 0x00];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Component {
    Headset,
    Right,
    Left,
    Case,
}

impl Component {
    fn from_byte(byte: u8) -> Option<Self> {
        match byte {
            0x01 => Some(Self::Headset),
            0x02 => Some(Self::Right),
            0x04 => Some(Self::Left),
            0x08 => Some(Self::Case),
            _ => None,
        }
    }

    pub fn is_wearable(self) -> bool {
        !matches!(self, Self::Case)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BatteryStatus {
    Charging,
    Discharging,
}

impl BatteryStatus {
    fn from_byte(byte: u8) -> Option<Self> {
        match byte {
            0x01 => Some(Self::Charging),
            0x02 => Some(Self::Discharging),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BatteryReading {
    pub component: Component,
    pub level: u8,
    pub status: BatteryStatus,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BatteryReport {
    pub readings: Vec<BatteryReading>,
}

impl BatteryReport {
    pub fn aggregate_percentage(&self) -> Option<u8> {
        let discharging_min = self
            .readings
            .iter()
            .filter(|r| r.component.is_wearable() && r.status == BatteryStatus::Discharging)
            .map(|r| r.level)
            .min();

        if discharging_min.is_some() {
            return discharging_min;
        }

        self.readings
            .iter()
            .filter(|r| r.component.is_wearable() && r.status == BatteryStatus::Charging)
            .map(|r| r.level)
            .min()
    }
}

pub fn has_aap_uuid(uuids: &[String]) -> bool {
    uuids.iter().any(|u| u.eq_ignore_ascii_case(AAP_UUID))
}

pub fn parse_battery_packet(data: &[u8]) -> Option<BatteryReport> {
    if !data.starts_with(&BATTERY_STATUS_PREFIX) || data.len() < 7 {
        return None;
    }

    let count = usize::from(data[6]);
    if !(1..=3).contains(&count) || data.len() != 7 + 5 * count {
        return None;
    }

    let mut readings = Vec::with_capacity(count);
    for &[comp, tag, level, status_byte, _footer] in data[7..].as_chunks::<5>().0 {
        // Validate each 5-byte entry independently so a disconnected or quirky
        // case record (whose trailing byte may be 0x00) never discards valid buds.
        let Some(component) = Component::from_byte(comp) else {
            continue;
        };
        if tag != 0x01 || level > 100 {
            continue;
        }
        let Some(status) = BatteryStatus::from_byte(status_byte) else {
            continue;
        };
        readings.push(BatteryReading {
            component,
            level,
            status,
        });
    }

    Some(BatteryReport { readings })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HandshakeState {
    AwaitingHandshakeAck,
    AwaitingFeaturesAck,
    Subscribed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HandshakeAction {
    pub send: Option<&'static [u8]>,
    pub start_features_fallback: bool,
    pub battery: Option<BatteryReport>,
}

impl HandshakeState {
    pub fn on_packet(&mut self, data: &[u8]) -> HandshakeAction {
        let battery = parse_battery_packet(data);
        let mut send = None;
        let mut start_features_fallback = false;

        match *self {
            Self::AwaitingHandshakeAck if data.starts_with(&HANDSHAKE_ACK_PREFIX) => {
                *self = Self::AwaitingFeaturesAck;
                send = Some(SET_SPECIFIC_FEATURES.as_slice());
                start_features_fallback = true;
            }
            Self::AwaitingFeaturesAck if data.starts_with(&FEATURES_ACK_PREFIX) => {
                *self = Self::Subscribed;
                send = Some(REQUEST_NOTIFICATIONS.as_slice());
            }
            _ => {}
        }

        HandshakeAction {
            send,
            start_features_fallback,
            battery,
        }
    }

    pub fn on_features_fallback_timeout(&mut self) -> Option<&'static [u8]> {
        if *self == Self::AwaitingFeaturesAck {
            *self = Self::Subscribed;
            Some(REQUEST_NOTIFICATIONS.as_slice())
        } else {
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn battery_packet(entries: &[[u8; 5]]) -> Vec<u8> {
        let mut buf = Vec::from(BATTERY_STATUS_PREFIX);
        buf.push(entries.len() as u8);
        for entry in entries {
            buf.extend_from_slice(entry);
        }
        buf
    }

    #[test]
    fn parses_left_right_case_and_picks_lower_discharging_bud() {
        let pkt = battery_packet(&[
            [0x04, 0x01, 88, 0x02, 0x01],
            [0x02, 0x01, 94, 0x02, 0x01],
            [0x08, 0x01, 45, 0x02, 0x01],
        ]);
        let report = parse_battery_packet(&pkt).unwrap();
        assert_eq!(report.readings.len(), 3);
        assert_eq!(report.aggregate_percentage(), Some(88));
    }

    #[test]
    fn prefers_worn_discharging_bud_over_charging_bud_in_case() {
        let pkt = battery_packet(&[
            [0x04, 0x01, 72, 0x02, 0x01],
            [0x02, 0x01, 30, 0x01, 0x01],
            [0x08, 0x01, 95, 0x01, 0x01],
        ]);
        let report = parse_battery_packet(&pkt).unwrap();
        assert_eq!(report.aggregate_percentage(), Some(72));
    }

    #[test]
    fn falls_back_to_min_charging_bud_when_all_buds_charging() {
        let pkt = battery_packet(&[
            [0x04, 0x01, 60, 0x01, 0x01],
            [0x02, 0x01, 55, 0x01, 0x01],
            [0x08, 0x01, 10, 0x02, 0x01],
        ]);
        let report = parse_battery_packet(&pkt).unwrap();
        assert_eq!(report.aggregate_percentage(), Some(55));
    }

    #[test]
    fn supports_single_headset_component() {
        let pkt = battery_packet(&[[0x01, 0x01, 81, 0x02, 0x01]]);
        let report = parse_battery_packet(&pkt).unwrap();
        assert_eq!(report.aggregate_percentage(), Some(81));
    }

    #[test]
    fn ignores_case_only_and_disconnected_records() {
        let pkt = battery_packet(&[
            [0x04, 0x01, 0x7f, 0x04, 0x01],
            [0x02, 0x01, 0x00, 0x04, 0x00],
            [0x08, 0x01, 100, 0x02, 0x01],
        ]);
        let report = parse_battery_packet(&pkt).unwrap();
        assert_eq!(report.readings.len(), 1);
        assert_eq!(report.aggregate_percentage(), None);
    }

    #[test]
    fn malformed_case_entry_does_not_drop_valid_buds() {
        let pkt = battery_packet(&[
            [0x04, 0x01, 91, 0x02, 0x01],
            [0x08, 0x01, 50, 0x02, 0x00],
            [0x99, 0x00, 255, 0x00, 0x00],
        ]);
        let report = parse_battery_packet(&pkt).unwrap();
        assert_eq!(report.aggregate_percentage(), Some(91));
    }

    #[test]
    fn rejects_invalid_header_count_or_length() {
        assert!(parse_battery_packet(&[]).is_none());
        assert!(parse_battery_packet(&[0x04, 0x00, 0x04, 0x00, 0x04, 0x00]).is_none());
        assert!(parse_battery_packet(&[0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x00]).is_none());
        assert!(
            parse_battery_packet(&battery_packet(&[
                [0x01, 0x01, 50, 0x02, 0x01],
                [0x02, 0x01, 50, 0x02, 0x01],
                [0x04, 0x01, 50, 0x02, 0x01],
                [0x08, 0x01, 50, 0x02, 0x01],
            ]))
            .is_none()
        );
        let mut truncated = battery_packet(&[[0x04, 0x01, 50, 0x02, 0x01]]);
        truncated.pop();
        assert!(parse_battery_packet(&truncated).is_none());
    }

    #[test]
    fn handshake_advances_normally_and_parses_early_battery() {
        let mut state = HandshakeState::AwaitingHandshakeAck;

        let early_batt = battery_packet(&[[0x04, 0x01, 64, 0x02, 0x01]]);
        let act = state.on_packet(&early_batt);
        assert_eq!(state, HandshakeState::AwaitingHandshakeAck);
        assert!(act.send.is_none());
        assert_eq!(act.battery.unwrap().aggregate_percentage(), Some(64));

        let act = state.on_packet(&[0x01, 0x00, 0x04, 0x00, 0x00, 0x00]);
        assert_eq!(state, HandshakeState::AwaitingFeaturesAck);
        assert_eq!(act.send, Some(SET_SPECIFIC_FEATURES.as_slice()));
        assert!(act.start_features_fallback);

        let act = state.on_packet(&[0x04, 0x00, 0x04, 0x00, 0x2b, 0x00, 0x01]);
        assert_eq!(state, HandshakeState::Subscribed);
        assert_eq!(act.send, Some(REQUEST_NOTIFICATIONS.as_slice()));
        assert!(!act.start_features_fallback);

        let late = state.on_packet(&[0x04, 0x00, 0x04, 0x00, 0x2b, 0x00]);
        assert!(late.send.is_none());
        assert!(state.on_features_fallback_timeout().is_none());
    }

    #[test]
    fn handshake_fallback_timer_subscribes_without_features_ack() {
        let mut state = HandshakeState::AwaitingHandshakeAck;
        let _ = state.on_packet(&HANDSHAKE_ACK_PREFIX);
        assert_eq!(state, HandshakeState::AwaitingFeaturesAck);

        let send = state.on_features_fallback_timeout();
        assert_eq!(send, Some(REQUEST_NOTIFICATIONS.as_slice()));
        assert_eq!(state, HandshakeState::Subscribed);

        let late = state.on_packet(&FEATURES_ACK_PREFIX);
        assert!(late.send.is_none());
    }

    #[test]
    fn uuid_match_is_case_insensitive() {
        assert!(has_aap_uuid(&[
            "0000110b-0000-1000-8000-00805f9b34fb".into(),
            "74EC2172-0BAD-4D01-8F77-997B2BE0722A".into(),
        ]));
        assert!(!has_aap_uuid(&[
            "0000110b-0000-1000-8000-00805f9b34fb".into(),
        ]));
    }
}
