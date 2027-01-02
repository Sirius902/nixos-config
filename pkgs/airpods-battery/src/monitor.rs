use std::collections::{HashMap, HashSet};
use std::time::Duration;

use futures_util::StreamExt;
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;
use zbus::MatchRule;
use zbus::fdo::DBusProxy;
use zbus::message::Type as MessageType;
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};

use crate::aap::{AAP_PSM, has_aap_uuid};
use crate::l2cap::{L2capSeqPacket, is_non_retryable_connect_error, parse_bdaddr};
use crate::log::{log_debug, log_info, log_warn};
use crate::provider::{AdapterRegistry, is_missing_bluez_error};
use crate::session::{SessionEnd, run_aap_session};

const BLUEZ_SERVICE: &str = "org.bluez";
const ADAPTER_IFACE: &str = "org.bluez.Adapter1";
const BATTERY_PROVIDER_MANAGER_IFACE: &str = "org.bluez.BatteryProviderManager1";
const DEVICE_IFACE: &str = "org.bluez.Device1";
const MEDIA_CONTROL_IFACE: &str = "org.bluez.MediaControl1";
const MEDIA_TRANSPORT_IFACE: &str = "org.bluez.MediaTransport1";
const BEARER_BREDR_IFACE: &str = "org.bluez.Bearer.BREDR1";
const BEARER_LE_IFACE: &str = "org.bluez.Bearer.LE1";
const A2DP_SOURCE_UUID: &str = "0000110a-0000-1000-8000-00805f9b34fb";
const A2DP_SINK_UUID: &str = "0000110b-0000-1000-8000-00805f9b34fb";

const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
const RETRY_BACKOFFS: [Duration; 4] = [
    Duration::from_secs(2),
    Duration::from_secs(4),
    Duration::from_secs(8),
    Duration::from_secs(16),
];
const SHUTDOWN_WAIT_TIMEOUT: Duration = Duration::from_secs(2);

pub type PropsMap = HashMap<String, OwnedValue>;
pub type IfacesMap = HashMap<String, PropsMap>;
pub type ManagedObjects = HashMap<OwnedObjectPath, IfacesMap>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdapterInfo {
    pub address: Option<[u8; 6]>,
    pub has_battery_manager: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceInfo {
    pub adapter: OwnedObjectPath,
    pub address: [u8; 6],
    pub paired: bool,
    pub connected: bool,
    pub services_resolved: bool,
    pub has_aap_uuid: bool,
    pub has_le_bearer: bool,
    pub bredr_connected: Option<bool>,
    pub media_control_connected: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EligibleDevice {
    pub adapter_path: OwnedObjectPath,
    pub local_bdaddr: [u8; 6],
    pub remote_bdaddr: [u8; 6],
    pub has_le_bearer: bool,
    pub bredr_prop_available: bool,
}

#[derive(Debug, Default)]
pub struct BluezState {
    pub adapters: HashMap<OwnedObjectPath, AdapterInfo>,
    pub devices: HashMap<OwnedObjectPath, DeviceInfo>,
    bredr_transports: HashMap<OwnedObjectPath, OwnedObjectPath>,
}

impl BluezState {
    pub fn clear(&mut self) {
        self.adapters.clear();
        self.devices.clear();
        self.bredr_transports.clear();
    }

    pub fn apply_managed_objects(&mut self, objects: ManagedObjects) {
        self.clear();

        // Pass 1: adapters (GetManagedObjects iteration order is arbitrary).
        for (path, ifaces) in &objects {
            if ifaces.contains_key(ADAPTER_IFACE)
                || ifaces.contains_key(BATTERY_PROVIDER_MANAGER_IFACE)
            {
                self.merge_adapter(path, ifaces);
            }
        }

        // Pass 2: devices and BR/EDR A2DP transports.
        for (path, ifaces) in &objects {
            self.merge_non_adapter(path, ifaces);
        }
    }

    pub fn apply_interfaces_added(&mut self, path: &OwnedObjectPath, ifaces: &IfacesMap) {
        if ifaces.contains_key(ADAPTER_IFACE) || ifaces.contains_key(BATTERY_PROVIDER_MANAGER_IFACE)
        {
            self.merge_adapter(path, ifaces);
        }
        self.merge_non_adapter(path, ifaces);
    }

    pub fn apply_interfaces_removed(
        &mut self,
        path: &OwnedObjectPath,
        removed_ifaces: &[String],
    ) -> Vec<OwnedObjectPath> {
        let mut unregistered_adapters = Vec::new();

        for iface in removed_ifaces {
            match iface.as_str() {
                ADAPTER_IFACE => {
                    if self.adapters.remove(path).is_some() {
                        unregistered_adapters.push(path.clone());
                    }
                    let mut removed_devices = HashSet::new();
                    self.devices.retain(|dev_path, dev| {
                        if dev.adapter == *path {
                            removed_devices.insert(dev_path.clone());
                            false
                        } else {
                            true
                        }
                    });
                    if !removed_devices.is_empty() {
                        self.bredr_transports
                            .retain(|_, dev| !removed_devices.contains(dev));
                    }
                }
                BATTERY_PROVIDER_MANAGER_IFACE => {
                    if let Some(adapter) = self.adapters.get_mut(path) {
                        adapter.has_battery_manager = false;
                        unregistered_adapters.push(path.clone());
                    }
                }
                // Only drop a device when Device1 itself disappears; BlueZ also
                // emits InterfacesRemoved for org.bluez.Battery1 on teardown.
                DEVICE_IFACE => {
                    self.devices.remove(path);
                    self.bredr_transports.retain(|_, dev| dev != path);
                }
                MEDIA_CONTROL_IFACE => {
                    if let Some(dev) = self.devices.get_mut(path) {
                        dev.media_control_connected = false;
                    }
                }
                BEARER_BREDR_IFACE => {
                    if let Some(dev) = self.devices.get_mut(path) {
                        dev.bredr_connected = None;
                    }
                }
                BEARER_LE_IFACE => {
                    if let Some(dev) = self.devices.get_mut(path) {
                        dev.has_le_bearer = false;
                    }
                }
                MEDIA_TRANSPORT_IFACE => {
                    self.bredr_transports.remove(path);
                }
                _ => {}
            }
        }

        unregistered_adapters
    }

    pub fn apply_properties_changed(
        &mut self,
        path: &OwnedObjectPath,
        iface: &str,
        changed: &PropsMap,
    ) {
        match iface {
            ADAPTER_IFACE => {
                if let Some(adapter) = self.adapters.get_mut(path)
                    && let Some(addr) = prop_str(changed, "Address").and_then(parse_bdaddr)
                {
                    adapter.address = Some(addr);
                }
            }
            DEVICE_IFACE => {
                if let Some(dev) = self.devices.get_mut(path) {
                    update_device_props(dev, changed);
                }
            }
            MEDIA_CONTROL_IFACE => {
                if let Some(dev) = self.devices.get_mut(path)
                    && let Some(connected) = prop_bool(changed, "Connected")
                {
                    dev.media_control_connected = connected;
                }
            }
            BEARER_BREDR_IFACE => {
                if let Some(dev) = self.devices.get_mut(path)
                    && let Some(connected) = prop_bool(changed, "Connected")
                {
                    dev.bredr_connected = Some(connected);
                }
            }
            _ => {}
        }
    }

    pub fn registerable_adapters(&self) -> Vec<OwnedObjectPath> {
        self.adapters
            .iter()
            .filter(|(_, info)| info.has_battery_manager)
            .map(|(path, _)| path.clone())
            .collect()
    }

    pub fn is_eligible(&self, device_path: &OwnedObjectPath) -> Option<EligibleDevice> {
        let dev = self.devices.get(device_path)?;
        if !(dev.paired && dev.connected && dev.services_resolved && dev.has_aap_uuid) {
            return None;
        }

        let adapter = self.adapters.get(&dev.adapter)?;
        if !adapter.has_battery_manager {
            return None;
        }
        let local_bdaddr = adapter.address?;

        // Dual-mode AirPods set Device1.Connected on BLE-only links while
        // Bearer.BREDR1 exposes no properties unless BlueZ Experimental=true.
        // Require a BR/EDR-exclusive profile so L2CAP connect never pages.
        let bredr_active = match dev.bredr_connected {
            Some(connected) => connected,
            None if dev.has_le_bearer => {
                dev.media_control_connected || self.has_bredr_transport(device_path)
            }
            None => true,
        };
        if !bredr_active {
            return None;
        }

        Some(EligibleDevice {
            adapter_path: dev.adapter.clone(),
            local_bdaddr,
            remote_bdaddr: dev.address,
            has_le_bearer: dev.has_le_bearer,
            bredr_prop_available: dev.bredr_connected.is_some(),
        })
    }

    fn has_bredr_transport(&self, device_path: &OwnedObjectPath) -> bool {
        self.bredr_transports.values().any(|dev| dev == device_path)
    }

    fn merge_adapter(&mut self, path: &OwnedObjectPath, ifaces: &IfacesMap) {
        let entry = self
            .adapters
            .entry(path.clone())
            .or_insert_with(|| AdapterInfo {
                address: None,
                has_battery_manager: false,
            });
        if let Some(props) = ifaces.get(ADAPTER_IFACE)
            && let Some(addr) = prop_str(props, "Address").and_then(parse_bdaddr)
        {
            entry.address = Some(addr);
        }
        if ifaces.contains_key(BATTERY_PROVIDER_MANAGER_IFACE) {
            entry.has_battery_manager = true;
        }
    }

    fn merge_non_adapter(&mut self, path: &OwnedObjectPath, ifaces: &IfacesMap) {
        if let Some(props) = ifaces.get(DEVICE_IFACE) {
            if let Some(existing) = self.devices.get_mut(path) {
                update_device_props(existing, props);
            } else if let Some(adapter) = prop_object_path(props, "Adapter")
                && let Some(address) = prop_str(props, "Address").and_then(parse_bdaddr)
            {
                let mut dev = DeviceInfo {
                    adapter,
                    address,
                    paired: false,
                    connected: false,
                    services_resolved: false,
                    has_aap_uuid: false,
                    has_le_bearer: false,
                    bredr_connected: None,
                    media_control_connected: false,
                };
                update_device_props(&mut dev, props);
                self.devices.insert(path.clone(), dev);
            }
        }

        if let Some(dev) = self.devices.get_mut(path) {
            if ifaces.contains_key(BEARER_LE_IFACE) {
                dev.has_le_bearer = true;
            }
            if let Some(props) = ifaces.get(BEARER_BREDR_IFACE)
                && let Some(connected) = prop_bool(props, "Connected")
            {
                dev.bredr_connected = Some(connected);
            }
            if let Some(props) = ifaces.get(MEDIA_CONTROL_IFACE)
                && let Some(connected) = prop_bool(props, "Connected")
            {
                dev.media_control_connected = connected;
            }
        }

        if let Some(props) = ifaces.get(MEDIA_TRANSPORT_IFACE)
            && let Some(device) = prop_object_path(props, "Device")
            && is_bredr_transport(path, props)
        {
            self.bredr_transports.insert(path.clone(), device);
        }
    }
}

fn is_bredr_transport(path: &OwnedObjectPath, props: &PropsMap) -> bool {
    if let Some(uuid) = prop_str(props, "UUID") {
        return uuid.eq_ignore_ascii_case(A2DP_SOURCE_UUID)
            || uuid.eq_ignore_ascii_case(A2DP_SINK_UUID);
    }
    path.as_str().contains("/sep")
}

fn update_device_props(dev: &mut DeviceInfo, props: &PropsMap) {
    if let Some(adapter) = prop_object_path(props, "Adapter") {
        dev.adapter = adapter;
    }
    if let Some(address) = prop_str(props, "Address").and_then(parse_bdaddr) {
        dev.address = address;
    }
    if let Some(paired) = prop_bool(props, "Paired") {
        dev.paired = paired;
    }
    if let Some(connected) = prop_bool(props, "Connected") {
        dev.connected = connected;
    }
    if let Some(resolved) = prop_bool(props, "ServicesResolved") {
        dev.services_resolved = resolved;
    }
    if let Some(uuids) = prop_string_list(props, "UUIDs") {
        dev.has_aap_uuid = has_aap_uuid(&uuids);
    }
}

fn prop_bool(props: &PropsMap, key: &str) -> Option<bool> {
    match props.get(key).map(|v| &**v) {
        Some(Value::Bool(b)) => Some(*b),
        _ => None,
    }
}

fn prop_str<'a>(props: &'a PropsMap, key: &str) -> Option<&'a str> {
    match props.get(key).map(|v| &**v) {
        Some(Value::Str(s)) => Some(s.as_str()),
        _ => None,
    }
}

fn prop_object_path(props: &PropsMap, key: &str) -> Option<OwnedObjectPath> {
    match props.get(key).map(|v| &**v) {
        Some(Value::ObjectPath(p)) => Some(OwnedObjectPath::from(p.clone())),
        _ => None,
    }
}

fn prop_string_list(props: &PropsMap, key: &str) -> Option<Vec<String>> {
    let Value::Array(arr) = &**props.get(key)? else {
        return None;
    };
    let mut out = Vec::with_capacity(arr.len());
    for item in arr.iter() {
        if let Value::Str(s) = item {
            out.push(s.to_string());
        }
    }
    Some(out)
}

#[derive(Debug)]
enum WorkerEvent {
    Battery {
        device_path: OwnedObjectPath,
        adapter_path: OwnedObjectPath,
        generation: u64,
        percentage: u8,
    },
    Cleared {
        device_path: OwnedObjectPath,
        generation: u64,
    },
    Exited {
        device_path: OwnedObjectPath,
        generation: u64,
    },
}

struct WorkerHandle {
    generation: u64,
    cancel_tx: watch::Sender<bool>,
    join: JoinHandle<()>,
}

const SYNC_RETRY_BACKOFFS: [Duration; 2] = [Duration::from_secs(1), Duration::from_secs(2)];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LoopExit {
    Shutdown,
    BusClosed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BredrCheck {
    Connected,
    Disconnected,
    Indeterminate,
}

fn is_authorized_signal_sender(
    iface: Option<&str>,
    member: Option<&str>,
    sender: Option<&str>,
    bluez_owner: Option<&str>,
) -> bool {
    match (iface, member) {
        (Some("org.freedesktop.DBus"), Some("NameOwnerChanged")) => {
            sender == Some("org.freedesktop.DBus")
        }
        (
            Some("org.freedesktop.DBus.ObjectManager"),
            Some("InterfacesAdded" | "InterfacesRemoved"),
        )
        | (Some("org.freedesktop.DBus.Properties"), Some("PropertiesChanged")) => {
            bluez_owner.is_some() && sender == bluez_owner
        }
        _ => false,
    }
}

pub async fn run(
    settle_delay: Duration,
    mut shutdown: watch::Receiver<bool>,
) -> Result<(), Box<dyn std::error::Error>> {
    let conn = zbus::Connection::system().await?;

    // Register match rules and drain MessageStream in a dedicated pump task
    // before the initial GetManagedObjects snapshot. Without a dedicated pump,
    // zbus's 64-slot broadcast buffer can block socket_reader while we await
    // outbound D-Bus calls (GetManagedObjects / RegisterBatteryProvider).
    install_match_rules(&conn).await?;
    let stream = zbus::MessageStream::from(&conn);
    let (signal_tx, mut signal_rx) = mpsc::unbounded_channel::<zbus::Message>();
    let signal_pump = tokio::spawn(async move {
        let mut stream = stream;
        while let Some(msg_res) = stream.next().await {
            let Ok(msg) = msg_res else {
                continue;
            };
            if msg.message_type() == MessageType::Signal && signal_tx.send(msg).is_err() {
                break;
            }
        }
    });

    let mut state = BluezState::default();
    let mut bluez_owner: Option<String> = None;
    let mut registry = AdapterRegistry::new(conn.clone());
    let mut workers: HashMap<OwnedObjectPath, WorkerHandle> = HashMap::new();
    let mut next_generation: u64 = 1;
    let (event_tx, mut event_rx) = mpsc::unbounded_channel::<WorkerEvent>();

    let init_res = sync_from_bluez_with_retries(
        &conn,
        &mut bluez_owner,
        &mut state,
        &mut registry,
        &mut workers,
        &mut next_generation,
        &event_tx,
        settle_delay,
        &mut shutdown,
    )
    .await;

    if let Err(err) = init_res {
        signal_pump.abort();
        let _ = signal_pump.await;
        stop_all_workers(&mut workers, true).await;
        registry.clear_all(false).await;
        return Err(err.into());
    }

    let exit_reason = loop {
        tokio::select! {
            biased;
            () = wait_cancelled(&mut shutdown) => {
                break LoopExit::Shutdown;
            }
            Some(ev) = event_rx.recv() => {
                handle_worker_event(ev, &workers, &mut registry).await;
            }
            maybe_msg = signal_rx.recv() => {
                let Some(msg) = maybe_msg else {
                    log_warn!("system D-Bus stream ended unexpectedly");
                    break LoopExit::BusClosed;
                };
                handle_dbus_signal(
                    &msg,
                    &conn,
                    &mut bluez_owner,
                    &mut state,
                    &mut registry,
                    &mut workers,
                    &mut next_generation,
                    &event_tx,
                    settle_delay,
                    &mut shutdown,
                )
                .await;
            }
        }
    };

    // Drop MessageStream before teardown so UnregisterBatteryProvider cannot
    // stall behind unread broadcast signals.
    signal_pump.abort();
    let _ = signal_pump.await;
    drop(signal_rx);

    match exit_reason {
        LoopExit::Shutdown => {
            log_info!("shutting down");
            stop_all_workers(&mut workers, true).await;
            registry.clear_all(true).await;
            Ok(())
        }
        LoopExit::BusClosed => {
            stop_all_workers(&mut workers, true).await;
            registry.clear_all(false).await;
            Err("system D-Bus stream ended unexpectedly".into())
        }
    }
}

async fn install_match_rules(conn: &zbus::Connection) -> zbus::Result<()> {
    let dbus = DBusProxy::new(conn).await?;
    let rules = [
        MatchRule::builder()
            .msg_type(MessageType::Signal)
            .sender("org.freedesktop.DBus")?
            .interface("org.freedesktop.DBus")?
            .member("NameOwnerChanged")?
            .arg(0, BLUEZ_SERVICE)?
            .build(),
        MatchRule::builder()
            .msg_type(MessageType::Signal)
            .sender(BLUEZ_SERVICE)?
            .interface("org.freedesktop.DBus.ObjectManager")?
            .member("InterfacesAdded")?
            .build(),
        MatchRule::builder()
            .msg_type(MessageType::Signal)
            .sender(BLUEZ_SERVICE)?
            .interface("org.freedesktop.DBus.ObjectManager")?
            .member("InterfacesRemoved")?
            .build(),
        MatchRule::builder()
            .msg_type(MessageType::Signal)
            .sender(BLUEZ_SERVICE)?
            .interface("org.freedesktop.DBus.Properties")?
            .member("PropertiesChanged")?
            .arg(0, DEVICE_IFACE)?
            .build(),
        MatchRule::builder()
            .msg_type(MessageType::Signal)
            .sender(BLUEZ_SERVICE)?
            .interface("org.freedesktop.DBus.Properties")?
            .member("PropertiesChanged")?
            .arg(0, MEDIA_CONTROL_IFACE)?
            .build(),
        MatchRule::builder()
            .msg_type(MessageType::Signal)
            .sender(BLUEZ_SERVICE)?
            .interface("org.freedesktop.DBus.Properties")?
            .member("PropertiesChanged")?
            .arg(0, BEARER_BREDR_IFACE)?
            .build(),
        MatchRule::builder()
            .msg_type(MessageType::Signal)
            .sender(BLUEZ_SERVICE)?
            .interface("org.freedesktop.DBus.Properties")?
            .member("PropertiesChanged")?
            .arg(0, ADAPTER_IFACE)?
            .build(),
    ];

    for rule in rules {
        dbus.add_match_rule(rule).await?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn sync_from_bluez_with_retries(
    conn: &zbus::Connection,
    bluez_owner: &mut Option<String>,
    state: &mut BluezState,
    registry: &mut AdapterRegistry,
    workers: &mut HashMap<OwnedObjectPath, WorkerHandle>,
    next_generation: &mut u64,
    event_tx: &mpsc::UnboundedSender<WorkerEvent>,
    settle_delay: Duration,
    shutdown: &mut watch::Receiver<bool>,
) -> zbus::Result<()> {
    for attempt in 0..=SYNC_RETRY_BACKOFFS.len() {
        match sync_from_bluez(
            conn,
            bluez_owner,
            state,
            registry,
            workers,
            next_generation,
            event_tx,
            settle_delay,
        )
        .await
        {
            Ok(()) => return Ok(()),
            Err(err) => {
                log_warn!("BlueZ sync attempt {} failed: {}", attempt + 1, err);
                let Some(&delay) = SYNC_RETRY_BACKOFFS.get(attempt) else {
                    return Err(err);
                };
                if !sleep_or_cancel(delay, shutdown).await {
                    return Ok(());
                }
            }
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn sync_from_bluez(
    conn: &zbus::Connection,
    bluez_owner: &mut Option<String>,
    state: &mut BluezState,
    registry: &mut AdapterRegistry,
    workers: &mut HashMap<OwnedObjectPath, WorkerHandle>,
    next_generation: &mut u64,
    event_tx: &mpsc::UnboundedSender<WorkerEvent>,
    settle_delay: Duration,
) -> zbus::Result<()> {
    let owner_reply = match conn
        .call_method(
            Some("org.freedesktop.DBus"),
            "/org/freedesktop/DBus",
            Some("org.freedesktop.DBus"),
            "GetNameOwner",
            &(BLUEZ_SERVICE,),
        )
        .await
    {
        Ok(reply) => reply,
        Err(err) if is_missing_bluez_error(&err) => {
            *bluez_owner = None;
            log_info!("org.bluez not on the bus yet; waiting for bluetoothd");
            return Ok(());
        }
        Err(err) => return Err(err),
    };
    *bluez_owner = Some(owner_reply.body().deserialize::<String>()?);

    let reply = match conn
        .call_method(
            Some(BLUEZ_SERVICE),
            "/",
            Some("org.freedesktop.DBus.ObjectManager"),
            "GetManagedObjects",
            &(),
        )
        .await
    {
        Ok(reply) => reply,
        Err(err) if is_missing_bluez_error(&err) => {
            *bluez_owner = None;
            log_info!("org.bluez not on the bus yet; waiting for bluetoothd");
            return Ok(());
        }
        Err(err) => return Err(err),
    };

    let objects = reply.body().deserialize::<ManagedObjects>()?;
    state.apply_managed_objects(objects);
    for adapter in state.registerable_adapters() {
        if let Err(err) = registry.register_adapter(&adapter).await {
            log_warn!(
                "failed to register battery provider on {}: {}",
                adapter.as_str(),
                err
            );
        }
    }

    reconcile_workers(
        conn,
        state,
        registry,
        workers,
        next_generation,
        event_tx,
        settle_delay,
    )
    .await;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn handle_dbus_signal(
    msg: &zbus::Message,
    conn: &zbus::Connection,
    bluez_owner: &mut Option<String>,
    state: &mut BluezState,
    registry: &mut AdapterRegistry,
    workers: &mut HashMap<OwnedObjectPath, WorkerHandle>,
    next_generation: &mut u64,
    event_tx: &mpsc::UnboundedSender<WorkerEvent>,
    settle_delay: Duration,
    shutdown: &mut watch::Receiver<bool>,
) {
    let header = msg.header();
    let iface = header.interface().map(|i| i.as_str());
    let member = header.member().map(|m| m.as_str());
    let sender = header.sender().map(|s| s.as_str());

    if !is_authorized_signal_sender(iface, member, sender, bluez_owner.as_deref()) {
        return;
    }

    match (iface, member) {
        (Some("org.freedesktop.DBus"), Some("NameOwnerChanged")) => {
            let Ok((name, old_owner, new_owner)) =
                msg.body().deserialize::<(String, String, String)>()
            else {
                return;
            };
            if name != BLUEZ_SERVICE {
                return;
            }
            if !old_owner.is_empty() {
                log_info!("org.bluez owner lost; tearing down active workers");
                *bluez_owner = None;
                stop_all_workers(workers, false).await;
                registry.clear_all(false).await;
                state.clear();
            }
            if !new_owner.is_empty() {
                log_info!("org.bluez appeared ({}); resyncing", new_owner);
                *bluez_owner = Some(new_owner);
                if let Err(err) = sync_from_bluez_with_retries(
                    conn,
                    bluez_owner,
                    state,
                    registry,
                    workers,
                    next_generation,
                    event_tx,
                    settle_delay,
                    shutdown,
                )
                .await
                {
                    log_warn!("resync after org.bluez restart failed: {}", err);
                }
            }
        }
        (Some("org.freedesktop.DBus.ObjectManager"), Some("InterfacesAdded")) => {
            let Ok((path, ifaces)) = msg.body().deserialize::<(OwnedObjectPath, IfacesMap)>()
            else {
                return;
            };
            state.apply_interfaces_added(&path, &ifaces);
            if ifaces.contains_key(BATTERY_PROVIDER_MANAGER_IFACE)
                && let Err(err) = registry.register_adapter(&path).await
            {
                log_warn!(
                    "failed to register battery provider on {}: {}",
                    path.as_str(),
                    err
                );
            }
            reconcile_workers(
                conn,
                state,
                registry,
                workers,
                next_generation,
                event_tx,
                settle_delay,
            )
            .await;
        }
        (Some("org.freedesktop.DBus.ObjectManager"), Some("InterfacesRemoved")) => {
            let Ok((path, removed)) = msg.body().deserialize::<(OwnedObjectPath, Vec<String>)>()
            else {
                return;
            };
            let removed_adapters = state.apply_interfaces_removed(&path, &removed);
            for adapter in removed_adapters {
                registry.unregister_adapter(&adapter, false).await;
            }
            reconcile_workers(
                conn,
                state,
                registry,
                workers,
                next_generation,
                event_tx,
                settle_delay,
            )
            .await;
        }
        (Some("org.freedesktop.DBus.Properties"), Some("PropertiesChanged")) => {
            let Some(path) = header.path().map(|p| OwnedObjectPath::from(p.to_owned())) else {
                return;
            };
            let Ok((changed_iface, changed, _invalidated)) =
                msg.body().deserialize::<(String, PropsMap, Vec<String>)>()
            else {
                return;
            };
            state.apply_properties_changed(&path, &changed_iface, &changed);
            reconcile_workers(
                conn,
                state,
                registry,
                workers,
                next_generation,
                event_tx,
                settle_delay,
            )
            .await;
        }
        _ => {}
    }
}

#[derive(Debug, PartialEq, Eq)]
enum RegistryUpdate {
    Upsert {
        adapter_path: OwnedObjectPath,
        device_path: OwnedObjectPath,
        percentage: u8,
    },
    Remove {
        device_path: OwnedObjectPath,
    },
}

fn process_worker_event(
    event: WorkerEvent,
    workers: &HashMap<OwnedObjectPath, WorkerHandle>,
) -> Option<RegistryUpdate> {
    match event {
        WorkerEvent::Battery {
            device_path,
            adapter_path,
            generation,
            percentage,
        } => workers
            .get(&device_path)
            .is_some_and(|w| w.generation == generation)
            .then_some(RegistryUpdate::Upsert {
                adapter_path,
                device_path,
                percentage,
            }),
        WorkerEvent::Cleared {
            device_path,
            generation,
        }
        | WorkerEvent::Exited {
            device_path,
            generation,
        } => {
            // Keep the exited entry in `workers` until the device becomes
            // ineligible so unrelated D-Bus signals cannot trigger retries
            // after non-retryable errors or exhausted backoff.
            workers
                .get(&device_path)
                .is_some_and(|w| w.generation == generation)
                .then_some(RegistryUpdate::Remove { device_path })
        }
    }
}

async fn handle_worker_event(
    event: WorkerEvent,
    workers: &HashMap<OwnedObjectPath, WorkerHandle>,
    registry: &mut AdapterRegistry,
) {
    match process_worker_event(event, workers) {
        Some(RegistryUpdate::Upsert {
            adapter_path,
            device_path,
            percentage,
        }) => {
            if let Err(err) = registry
                .upsert_battery(&adapter_path, &device_path, percentage)
                .await
            {
                log_warn!(
                    "failed to publish battery for {}: {}",
                    device_path.as_str(),
                    err
                );
            }
        }
        Some(RegistryUpdate::Remove { device_path }) => {
            registry.remove_battery(&device_path).await;
        }
        None => {}
    }
}

async fn reconcile_workers(
    conn: &zbus::Connection,
    state: &BluezState,
    registry: &mut AdapterRegistry,
    workers: &mut HashMap<OwnedObjectPath, WorkerHandle>,
    next_generation: &mut u64,
    event_tx: &mpsc::UnboundedSender<WorkerEvent>,
    settle_delay: Duration,
) {
    let mut eligible_now: HashSet<OwnedObjectPath> = HashSet::new();

    for device_path in state.devices.keys() {
        if let Some(eligible) = state.is_eligible(device_path) {
            if !registry.is_registered(&eligible.adapter_path)
                && let Err(err) = registry.register_adapter(&eligible.adapter_path).await
            {
                log_warn!(
                    "deferring AAP worker for {}: battery provider registration on {} failed: {}",
                    device_path.as_str(),
                    eligible.adapter_path.as_str(),
                    err
                );
                continue;
            }
            eligible_now.insert(device_path.clone());
            if !workers.contains_key(device_path) {
                let generation = *next_generation;
                *next_generation += 1;

                let (cancel_tx, cancel_rx) = watch::channel(false);
                let join = tokio::spawn(run_device_worker(
                    conn.clone(),
                    device_path.clone(),
                    eligible,
                    generation,
                    settle_delay,
                    cancel_rx,
                    event_tx.clone(),
                ));
                workers.insert(
                    device_path.clone(),
                    WorkerHandle {
                        generation,
                        cancel_tx,
                        join,
                    },
                );
            }
        }
    }

    let stale: Vec<OwnedObjectPath> = workers
        .keys()
        .filter(|path| !eligible_now.contains(*path))
        .cloned()
        .collect();

    for device_path in stale {
        if let Some(handle) = workers.remove(&device_path) {
            let _ = handle.cancel_tx.send(true);
            registry.remove_battery(&device_path).await;
        }
    }
}

async fn stop_all_workers(workers: &mut HashMap<OwnedObjectPath, WorkerHandle>, await_join: bool) {
    let handles: Vec<WorkerHandle> = workers.drain().map(|(_, h)| h).collect();
    for handle in &handles {
        let _ = handle.cancel_tx.send(true);
    }
    if await_join {
        let _ = tokio::time::timeout(SHUTDOWN_WAIT_TIMEOUT, async {
            for handle in handles {
                let _ = handle.join.await;
            }
        })
        .await;
    }
}

async fn run_device_worker(
    conn: zbus::Connection,
    device_path: OwnedObjectPath,
    eligible: EligibleDevice,
    generation: u64,
    settle_delay: Duration,
    mut cancel_rx: watch::Receiver<bool>,
    event_tx: mpsc::UnboundedSender<WorkerEvent>,
) {
    log_debug!(
        "starting AAP worker (gen {}) for {}",
        generation,
        device_path.as_str()
    );

    if !sleep_or_cancel(settle_delay, &mut cancel_rx).await {
        let _ = event_tx.send(WorkerEvent::Exited {
            device_path,
            generation,
        });
        return;
    }

    let mut attempt = 0usize;
    loop {
        if *cancel_rx.borrow() {
            break;
        }

        let Some(bredr) = run_or_cancel(
            &mut cancel_rx,
            verify_bredr_connected(&conn, &device_path, &eligible),
        )
        .await
        else {
            break;
        };

        match bredr {
            BredrCheck::Connected => {}
            BredrCheck::Disconnected => {
                log_debug!(
                    "skipping L2CAP connect for {}: device no longer BR/EDR-connected",
                    device_path.as_str()
                );
                break;
            }
            BredrCheck::Indeterminate => {
                log_warn!(
                    "transient D-Bus error verifying BR/EDR state for {}; will retry",
                    device_path.as_str()
                );
                let Some(&delay) = RETRY_BACKOFFS.get(attempt) else {
                    break;
                };
                attempt += 1;
                if !sleep_or_cancel(delay, &mut cancel_rx).await {
                    break;
                }
                continue;
            }
        }

        let Some(connect_res) = run_or_cancel(
            &mut cancel_rx,
            L2capSeqPacket::connect(
                eligible.local_bdaddr,
                eligible.remote_bdaddr,
                AAP_PSM,
                CONNECT_TIMEOUT,
            ),
        )
        .await
        else {
            break;
        };

        match connect_res {
            Ok(sock) => {
                log_debug!("AAP L2CAP connected to {}", device_path.as_str());
                let started = tokio::time::Instant::now();
                let mut saw_battery = false;
                let res = run_aap_session(&sock, &mut cancel_rx, |percentage| {
                    saw_battery = true;
                    let _ = event_tx.send(WorkerEvent::Battery {
                        device_path: device_path.clone(),
                        adapter_path: eligible.adapter_path.clone(),
                        generation,
                        percentage,
                    });
                })
                .await;

                if saw_battery && started.elapsed() >= Duration::from_secs(10) {
                    attempt = 0;
                }

                match res {
                    Ok(SessionEnd::Cancelled) => break,
                    Ok(SessionEnd::Eof) => {
                        log_debug!("AAP L2CAP closed by peer for {}", device_path.as_str());
                    }
                    Err(err) => {
                        log_warn!("AAP session error for {}: {}", device_path.as_str(), err);
                    }
                }
            }
            Err(err) => {
                log_warn!(
                    "AAP L2CAP connect failed for {} (attempt {}): {}",
                    device_path.as_str(),
                    attempt + 1,
                    err
                );
                if is_non_retryable_connect_error(&err) {
                    break;
                }
            }
        }

        let _ = event_tx.send(WorkerEvent::Cleared {
            device_path: device_path.clone(),
            generation,
        });

        let Some(&delay) = RETRY_BACKOFFS.get(attempt) else {
            break;
        };
        attempt += 1;
        if !sleep_or_cancel(delay, &mut cancel_rx).await {
            break;
        }
    }

    let _ = event_tx.send(WorkerEvent::Exited {
        device_path,
        generation,
    });
}

async fn wait_cancelled(cancel_rx: &mut watch::Receiver<bool>) {
    while !*cancel_rx.borrow() {
        if cancel_rx.changed().await.is_err() {
            break;
        }
    }
}

async fn run_or_cancel<T, F>(cancel_rx: &mut watch::Receiver<bool>, fut: F) -> Option<T>
where
    F: std::future::Future<Output = T>,
{
    if *cancel_rx.borrow() {
        return None;
    }
    tokio::select! {
        biased;
        () = wait_cancelled(cancel_rx) => None,
        val = fut => Some(val),
    }
}

async fn sleep_or_cancel(duration: Duration, cancel_rx: &mut watch::Receiver<bool>) -> bool {
    run_or_cancel(cancel_rx, tokio::time::sleep(duration))
        .await
        .is_some()
}

async fn verify_bredr_connected(
    conn: &zbus::Connection,
    device_path: &OwnedObjectPath,
    eligible: &EligibleDevice,
) -> BredrCheck {
    match get_bool_property(conn, device_path.as_ref(), DEVICE_IFACE, "Connected").await {
        Ok(true) => {}
        Ok(false) => return BredrCheck::Disconnected,
        Err(err) if is_missing_bluez_error(&err) => return BredrCheck::Disconnected,
        Err(_) => return BredrCheck::Indeterminate,
    }

    if eligible.bredr_prop_available {
        return match get_bool_property(conn, device_path.as_ref(), BEARER_BREDR_IFACE, "Connected")
            .await
        {
            Ok(true) => BredrCheck::Connected,
            Ok(false) => BredrCheck::Disconnected,
            Err(err) if is_missing_bluez_error(&err) => BredrCheck::Disconnected,
            Err(_) => BredrCheck::Indeterminate,
        };
    }

    if !eligible.has_le_bearer {
        return BredrCheck::Connected;
    }

    if matches!(
        get_bool_property(conn, device_path.as_ref(), MEDIA_CONTROL_IFACE, "Connected").await,
        Ok(true)
    ) {
        return BredrCheck::Connected;
    }

    // Fall back to checking active A2DP transports if MediaControl1 isn't up.
    let reply = match conn
        .call_method(
            Some(BLUEZ_SERVICE),
            "/",
            Some("org.freedesktop.DBus.ObjectManager"),
            "GetManagedObjects",
            &(),
        )
        .await
    {
        Ok(reply) => reply,
        Err(err) if is_missing_bluez_error(&err) => return BredrCheck::Disconnected,
        Err(_) => return BredrCheck::Indeterminate,
    };
    let Ok(objects) = reply.body().deserialize::<ManagedObjects>() else {
        return BredrCheck::Indeterminate;
    };
    let has_transport = objects.iter().any(|(path, ifaces)| {
        ifaces.get(MEDIA_TRANSPORT_IFACE).is_some_and(|props| {
            prop_object_path(props, "Device").as_ref() == Some(device_path)
                && is_bredr_transport(path, props)
        })
    });
    if has_transport {
        BredrCheck::Connected
    } else {
        BredrCheck::Disconnected
    }
}

async fn get_bool_property(
    conn: &zbus::Connection,
    path: ObjectPath<'_>,
    iface: &str,
    prop: &str,
) -> zbus::Result<bool> {
    let reply = conn
        .call_method(
            Some(BLUEZ_SERVICE),
            path,
            Some("org.freedesktop.DBus.Properties"),
            "Get",
            &(iface, prop),
        )
        .await?;
    let val = reply.body().deserialize::<OwnedValue>()?;
    match &*val {
        Value::Bool(b) => Ok(*b),
        _ => Ok(false),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::aap::AAP_UUID;

    fn path(s: &str) -> OwnedObjectPath {
        OwnedObjectPath::try_from(s).unwrap()
    }

    fn val_bool(b: bool) -> OwnedValue {
        OwnedValue::from(b)
    }

    fn val_str(s: &str) -> OwnedValue {
        OwnedValue::try_from(Value::from(s)).unwrap()
    }

    fn val_path(s: &str) -> OwnedValue {
        OwnedValue::try_from(Value::from(path(s))).unwrap()
    }

    fn val_strings(items: &[&str]) -> OwnedValue {
        let vec: Vec<String> = items.iter().map(|s| (*s).to_owned()).collect();
        OwnedValue::try_from(Value::from(vec)).unwrap()
    }

    fn adapter_ifaces(addr: &str) -> IfacesMap {
        let mut props = PropsMap::new();
        props.insert("Address".into(), val_str(addr));
        let mut ifaces = IfacesMap::new();
        ifaces.insert(ADAPTER_IFACE.into(), props);
        ifaces.insert(BATTERY_PROVIDER_MANAGER_IFACE.into(), PropsMap::new());
        ifaces
    }

    fn airpods_ifaces(adapter: &str, addr: &str, connected: bool, dual_mode: bool) -> IfacesMap {
        let mut dev = PropsMap::new();
        dev.insert("Adapter".into(), val_path(adapter));
        dev.insert("Address".into(), val_str(addr));
        dev.insert("Paired".into(), val_bool(true));
        dev.insert("Connected".into(), val_bool(connected));
        dev.insert("ServicesResolved".into(), val_bool(true));
        dev.insert("UUIDs".into(), val_strings(&[AAP_UUID]));

        let mut ifaces = IfacesMap::new();
        ifaces.insert(DEVICE_IFACE.into(), dev);
        if dual_mode {
            ifaces.insert(BEARER_LE_IFACE.into(), PropsMap::new());
            ifaces.insert(BEARER_BREDR_IFACE.into(), PropsMap::new());
        }
        ifaces
    }

    #[test]
    fn two_pass_managed_objects_and_dual_mode_passivity() {
        let mut objs = ManagedObjects::new();
        let dev_path = path("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3");
        let adapter_path = path("/org/bluez/hci0");

        // Dual-mode AirPods connected over BLE only: must NOT be eligible.
        objs.insert(
            dev_path.clone(),
            airpods_ifaces("/org/bluez/hci0", "CC:22:FE:5A:87:F3", true, true),
        );
        objs.insert(adapter_path.clone(), adapter_ifaces("84:9E:56:BA:50:76"));

        let mut state = BluezState::default();
        state.apply_managed_objects(objs);
        assert!(state.is_eligible(&dev_path).is_none());

        // Adding MediaControl1(Connected=true) makes it eligible.
        let mut mc = PropsMap::new();
        mc.insert("Connected".into(), val_bool(true));
        let mut added = IfacesMap::new();
        added.insert(MEDIA_CONTROL_IFACE.into(), mc);
        state.apply_interfaces_added(&dev_path, &added);

        let eligible = state.is_eligible(&dev_path).unwrap();
        assert_eq!(
            eligible.local_bdaddr,
            parse_bdaddr("84:9E:56:BA:50:76").unwrap()
        );
        assert_eq!(
            eligible.remote_bdaddr,
            parse_bdaddr("CC:22:FE:5A:87:F3").unwrap()
        );
    }

    #[test]
    fn a2dp_transport_alone_satisfies_dual_mode_bredr_guard() {
        let mut state = BluezState::default();
        let adapter_path = path("/org/bluez/hci0");
        let dev_path = path("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3");
        let tp_path = path("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3/sep2/fd0");

        state.apply_interfaces_added(&adapter_path, &adapter_ifaces("84:9E:56:BA:50:76"));
        state.apply_interfaces_added(
            &dev_path,
            &airpods_ifaces("/org/bluez/hci0", "CC:22:FE:5A:87:F3", true, true),
        );
        assert!(state.is_eligible(&dev_path).is_none());

        let mut tp_props = PropsMap::new();
        tp_props.insert("Device".into(), val_path(dev_path.as_str()));
        tp_props.insert("UUID".into(), val_str(A2DP_SOURCE_UUID));
        let mut tp_ifaces = IfacesMap::new();
        tp_ifaces.insert(MEDIA_TRANSPORT_IFACE.into(), tp_props);
        state.apply_interfaces_added(&tp_path, &tp_ifaces);
        assert!(state.is_eligible(&dev_path).is_some());

        state.apply_interfaces_removed(&tp_path, &[MEDIA_TRANSPORT_IFACE.into()]);
        assert!(state.is_eligible(&dev_path).is_none());
    }

    #[test]
    fn removing_battery1_interface_does_not_drop_tracked_device() {
        let mut state = BluezState::default();
        let adapter_path = path("/org/bluez/hci0");
        let dev_path = path("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3");

        state.apply_interfaces_added(&adapter_path, &adapter_ifaces("84:9E:56:BA:50:76"));
        state.apply_interfaces_added(
            &dev_path,
            &airpods_ifaces("/org/bluez/hci0", "CC:22:FE:5A:87:F3", true, false),
        );
        assert!(state.is_eligible(&dev_path).is_some());

        state.apply_interfaces_removed(&dev_path, &["org.bluez.Battery1".into()]);
        assert!(state.devices.contains_key(&dev_path));
        assert!(state.is_eligible(&dev_path).is_some());

        state.apply_interfaces_removed(&dev_path, &[DEVICE_IFACE.into()]);
        assert!(!state.devices.contains_key(&dev_path));
    }

    #[test]
    fn bredr_bearer_connected_property_overrides_fallback_when_present() {
        let mut state = BluezState::default();
        let adapter_path = path("/org/bluez/hci0");
        let dev_path = path("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3");

        state.apply_interfaces_added(&adapter_path, &adapter_ifaces("84:9E:56:BA:50:76"));
        let mut ifaces = airpods_ifaces("/org/bluez/hci0", "CC:22:FE:5A:87:F3", true, true);
        let mut bredr = PropsMap::new();
        bredr.insert("Connected".into(), val_bool(false));
        ifaces.insert(BEARER_BREDR_IFACE.into(), bredr);
        let mut mc = PropsMap::new();
        mc.insert("Connected".into(), val_bool(true));
        ifaces.insert(MEDIA_CONTROL_IFACE.into(), mc);
        state.apply_interfaces_added(&dev_path, &ifaces);
        assert!(state.is_eligible(&dev_path).is_none());

        let mut changed = PropsMap::new();
        changed.insert("Connected".into(), val_bool(true));
        state.apply_properties_changed(&dev_path, BEARER_BREDR_IFACE, &changed);
        assert!(state.is_eligible(&dev_path).is_some());
    }

    #[tokio::test]
    async fn stale_worker_generation_events_are_ignored() {
        let adapter_path = path("/org/bluez/hci0");
        let dev_path = path("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3");
        let (cancel_tx, _cancel_rx) = watch::channel(false);
        let mut workers = HashMap::new();
        workers.insert(
            dev_path.clone(),
            WorkerHandle {
                generation: 2,
                cancel_tx,
                join: tokio::spawn(async {}),
            },
        );

        assert_eq!(
            process_worker_event(
                WorkerEvent::Battery {
                    device_path: dev_path.clone(),
                    adapter_path: adapter_path.clone(),
                    generation: 1,
                    percentage: 42,
                },
                &workers,
            ),
            None
        );
        assert_eq!(
            process_worker_event(
                WorkerEvent::Cleared {
                    device_path: dev_path.clone(),
                    generation: 1,
                },
                &workers,
            ),
            None
        );
        assert_eq!(
            process_worker_event(
                WorkerEvent::Exited {
                    device_path: dev_path.clone(),
                    generation: 1,
                },
                &workers,
            ),
            None
        );

        assert_eq!(
            process_worker_event(
                WorkerEvent::Battery {
                    device_path: dev_path.clone(),
                    adapter_path: adapter_path.clone(),
                    generation: 2,
                    percentage: 88,
                },
                &workers,
            ),
            Some(RegistryUpdate::Upsert {
                adapter_path,
                device_path: dev_path.clone(),
                percentage: 88,
            })
        );
        assert_eq!(
            process_worker_event(
                WorkerEvent::Exited {
                    device_path: dev_path.clone(),
                    generation: 2,
                },
                &workers,
            ),
            Some(RegistryUpdate::Remove {
                device_path: dev_path.clone(),
            })
        );
        // Exited worker stays tracked until disconnect clears eligibility.
        assert!(workers.contains_key(&dev_path));
    }

    #[test]
    fn le_audio_transport_does_not_satisfy_dual_mode_bredr_guard() {
        let mut state = BluezState::default();
        let adapter_path = path("/org/bluez/hci0");
        let dev_path = path("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3");
        let tp_path = path("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3/pac_sink0/fd0");

        state.apply_interfaces_added(&adapter_path, &adapter_ifaces("84:9E:56:BA:50:76"));
        state.apply_interfaces_added(
            &dev_path,
            &airpods_ifaces("/org/bluez/hci0", "CC:22:FE:5A:87:F3", true, true),
        );

        let mut tp_props = PropsMap::new();
        tp_props.insert("Device".into(), val_path(dev_path.as_str()));
        tp_props.insert(
            "UUID".into(),
            val_str("00002bc9-0000-1000-8000-00805f9b34fb"),
        );
        let mut tp_ifaces = IfacesMap::new();
        tp_ifaces.insert(MEDIA_TRANSPORT_IFACE.into(), tp_props);
        state.apply_interfaces_added(&tp_path, &tp_ifaces);

        assert!(state.is_eligible(&dev_path).is_none());
    }

    #[test]
    fn removing_device_or_adapter_prunes_transports_and_child_devices() {
        let mut state = BluezState::default();
        let hci0 = path("/org/bluez/hci0");
        let hci1 = path("/org/bluez/hci1");
        let dev0 = path("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3");
        let dev1 = path("/org/bluez/hci1/dev_11_22_33_44_55_66");
        let tp0 = path("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3/sep2/fd0");
        let tp1 = path("/org/bluez/hci1/dev_11_22_33_44_55_66/sep1/fd0");

        state.apply_interfaces_added(&hci0, &adapter_ifaces("84:9E:56:BA:50:76"));
        state.apply_interfaces_added(&hci1, &adapter_ifaces("AA:BB:CC:DD:EE:FF"));
        state.apply_interfaces_added(
            &dev0,
            &airpods_ifaces("/org/bluez/hci0", "CC:22:FE:5A:87:F3", true, true),
        );
        state.apply_interfaces_added(
            &dev1,
            &airpods_ifaces("/org/bluez/hci1", "11:22:33:44:55:66", true, true),
        );

        for (tp, dev) in [(&tp0, &dev0), (&tp1, &dev1)] {
            let mut tp_props = PropsMap::new();
            tp_props.insert("Device".into(), val_path(dev.as_str()));
            tp_props.insert("UUID".into(), val_str(A2DP_SOURCE_UUID));
            let mut tp_ifaces = IfacesMap::new();
            tp_ifaces.insert(MEDIA_TRANSPORT_IFACE.into(), tp_props);
            state.apply_interfaces_added(tp, &tp_ifaces);
        }
        assert!(state.is_eligible(&dev0).is_some());
        assert!(state.is_eligible(&dev1).is_some());

        // Removing Device1 without MediaTransport1 removal must still prune its
        // transport so a later BLE-only re-add does not falsely pass.
        state.apply_interfaces_removed(&dev0, &[DEVICE_IFACE.into()]);
        state.apply_interfaces_added(
            &dev0,
            &airpods_ifaces("/org/bluez/hci0", "CC:22:FE:5A:87:F3", true, true),
        );
        assert!(state.is_eligible(&dev0).is_none());

        // Removing hci1 drops hci1, its child device, and its transport while
        // keeping hci0 intact.
        let removed = state.apply_interfaces_removed(&hci1, &[ADAPTER_IFACE.into()]);
        assert_eq!(removed, vec![hci1.clone()]);
        assert!(!state.devices.contains_key(&dev1));
        assert!(state.devices.contains_key(&dev0));
        assert!(state.bredr_transports.is_empty());
    }

    #[test]
    fn properties_changed_updates_eligibility_and_adapter_address() {
        let mut state = BluezState::default();
        let adapter_path = path("/org/bluez/hci0");
        let dev_path = path("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3");

        let mut bare_adapter = IfacesMap::new();
        bare_adapter.insert(ADAPTER_IFACE.into(), PropsMap::new());
        bare_adapter.insert(BATTERY_PROVIDER_MANAGER_IFACE.into(), PropsMap::new());
        state.apply_interfaces_added(&adapter_path, &bare_adapter);
        state.apply_interfaces_added(
            &dev_path,
            &airpods_ifaces("/org/bluez/hci0", "CC:22:FE:5A:87:F3", false, false),
        );
        assert!(state.is_eligible(&dev_path).is_none());

        let mut adapter_props = PropsMap::new();
        adapter_props.insert("Address".into(), val_str("84:9E:56:BA:50:76"));
        state.apply_properties_changed(&adapter_path, ADAPTER_IFACE, &adapter_props);
        assert!(state.is_eligible(&dev_path).is_none());

        let mut dev_props = PropsMap::new();
        dev_props.insert("Connected".into(), val_bool(true));
        state.apply_properties_changed(&dev_path, DEVICE_IFACE, &dev_props);
        assert!(state.is_eligible(&dev_path).is_some());

        dev_props.insert("ServicesResolved".into(), val_bool(false));
        state.apply_properties_changed(&dev_path, DEVICE_IFACE, &dev_props);
        assert!(state.is_eligible(&dev_path).is_none());
    }

    #[test]
    fn sender_authorization_rejects_spoofed_and_stale_senders() {
        assert!(is_authorized_signal_sender(
            Some("org.freedesktop.DBus"),
            Some("NameOwnerChanged"),
            Some("org.freedesktop.DBus"),
            Some(":1.10"),
        ));
        assert!(!is_authorized_signal_sender(
            Some("org.freedesktop.DBus"),
            Some("NameOwnerChanged"),
            Some(":1.999"),
            Some(":1.10"),
        ));
        assert!(is_authorized_signal_sender(
            Some("org.freedesktop.DBus.Properties"),
            Some("PropertiesChanged"),
            Some(":1.10"),
            Some(":1.10"),
        ));
        assert!(!is_authorized_signal_sender(
            Some("org.freedesktop.DBus.Properties"),
            Some("PropertiesChanged"),
            Some(":1.9"),
            Some(":1.10"),
        ));
        assert!(!is_authorized_signal_sender(
            Some("org.freedesktop.DBus.ObjectManager"),
            Some("InterfacesAdded"),
            Some(":1.10"),
            None,
        ));
    }
}
