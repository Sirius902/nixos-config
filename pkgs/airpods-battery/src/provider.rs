use std::collections::HashMap;

use zbus::interface;
use zbus::zvariant::{ObjectPath, OwnedObjectPath};

use crate::log::{log_debug, log_info, log_warn};

const PROVIDER_ROOT_PREFIX: &str = "/org/airpods_battery";
const BLUEZ_SERVICE: &str = "org.bluez";
const BATTERY_PROVIDER_MANAGER_IFACE: &str = "org.bluez.BatteryProviderManager1";
const BATTERY_SOURCE: &str = "AAP";

struct BatteryProvider {
    device: OwnedObjectPath,
    percentage: u8,
    // BlueZ reads Source only on object addition, never on PropertiesChanged.
    source: &'static str,
}

#[interface(name = "org.bluez.BatteryProvider1")]
impl BatteryProvider {
    #[zbus(property, name = "Device")]
    fn device(&self) -> ObjectPath<'_> {
        self.device.as_ref()
    }

    #[zbus(property, name = "Percentage")]
    fn percentage(&self) -> u8 {
        self.percentage
    }

    #[zbus(property, name = "Source")]
    fn source(&self) -> &str {
        self.source
    }
}

struct AdapterEntry {
    provider_root: OwnedObjectPath,
    devices: HashMap<OwnedObjectPath, OwnedObjectPath>,
}

pub struct AdapterRegistry {
    conn: zbus::Connection,
    adapters: HashMap<OwnedObjectPath, AdapterEntry>,
}

pub fn adapter_provider_root(adapter_path: &ObjectPath<'_>) -> Option<OwnedObjectPath> {
    let leaf = adapter_path.as_str().rsplit('/').next()?;
    if leaf.is_empty() {
        return None;
    }
    OwnedObjectPath::try_from(format!("{PROVIDER_ROOT_PREFIX}/{leaf}")).ok()
}

pub fn device_provider_path(
    provider_root: &ObjectPath<'_>,
    device_path: &ObjectPath<'_>,
) -> Option<OwnedObjectPath> {
    let leaf = device_path.as_str().rsplit('/').next()?;
    if leaf.is_empty() {
        return None;
    }
    OwnedObjectPath::try_from(format!("{}/{leaf}", provider_root.as_str())).ok()
}

impl AdapterRegistry {
    pub fn new(conn: zbus::Connection) -> Self {
        Self {
            conn,
            adapters: HashMap::new(),
        }
    }

    pub fn is_registered(&self, adapter_path: &OwnedObjectPath) -> bool {
        self.adapters.contains_key(adapter_path)
    }

    pub async fn register_adapter(&mut self, adapter_path: &OwnedObjectPath) -> zbus::Result<()> {
        if self.adapters.contains_key(adapter_path) {
            return Ok(());
        }

        let Some(provider_root) = adapter_provider_root(&adapter_path.as_ref()) else {
            return Ok(());
        };

        // Per-adapter ObjectManager root keeps BlueZ from matching a device
        // against the wrong controller on multi-adapter hosts.
        self.conn
            .object_server()
            .at(&provider_root, zbus::fdo::ObjectManager)
            .await?;

        let call_res = self
            .conn
            .call_method(
                Some(BLUEZ_SERVICE),
                adapter_path.as_ref(),
                Some(BATTERY_PROVIDER_MANAGER_IFACE),
                "RegisterBatteryProvider",
                &provider_root.as_ref(),
            )
            .await;

        if let Err(err) = call_res {
            let _ = self
                .conn
                .object_server()
                .remove::<zbus::fdo::ObjectManager, _>(&provider_root)
                .await;
            return Err(err);
        }

        log_info!(
            "registered BlueZ battery provider {} for {}",
            provider_root.as_str(),
            adapter_path.as_str()
        );
        self.adapters.insert(
            adapter_path.clone(),
            AdapterEntry {
                provider_root,
                devices: HashMap::new(),
            },
        );
        Ok(())
    }

    pub async fn upsert_battery(
        &mut self,
        adapter_path: &OwnedObjectPath,
        device_path: &OwnedObjectPath,
        percentage: u8,
    ) -> zbus::Result<()> {
        let Some(entry) = self.adapters.get_mut(adapter_path) else {
            return Ok(());
        };

        if let Some(obj_path) = entry.devices.get(device_path) {
            let iface_ref = self
                .conn
                .object_server()
                .interface::<_, BatteryProvider>(obj_path)
                .await?;
            let mut iface = iface_ref.get_mut().await;
            if iface.percentage != percentage {
                iface.percentage = percentage;
                iface.percentage_changed(iface_ref.signal_emitter()).await?;
                log_debug!(
                    "updated {} battery to {}%",
                    device_path.as_str(),
                    percentage
                );
            }
            return Ok(());
        }

        let Some(obj_path) =
            device_provider_path(&entry.provider_root.as_ref(), &device_path.as_ref())
        else {
            return Ok(());
        };

        self.conn
            .object_server()
            .at(
                &obj_path,
                BatteryProvider {
                    device: device_path.clone(),
                    percentage,
                    source: BATTERY_SOURCE,
                },
            )
            .await?;

        entry.devices.insert(device_path.clone(), obj_path);
        log_info!(
            "published {} battery: {}%",
            device_path.as_str(),
            percentage
        );
        Ok(())
    }

    pub async fn remove_battery(&mut self, device_path: &OwnedObjectPath) {
        let mut removed_path = None;
        for entry in self.adapters.values_mut() {
            if let Some(obj_path) = entry.devices.remove(device_path) {
                removed_path = Some(obj_path);
                break;
            }
        }

        if let Some(obj_path) = removed_path {
            let _ = self
                .conn
                .object_server()
                .remove::<BatteryProvider, _>(&obj_path)
                .await;
            log_info!("removed battery provider for {}", device_path.as_str());
        }
    }

    pub async fn unregister_adapter(&mut self, adapter_path: &OwnedObjectPath, notify_bluez: bool) {
        let Some(entry) = self.adapters.remove(adapter_path) else {
            return;
        };

        for obj_path in entry.devices.into_values() {
            let _ = self
                .conn
                .object_server()
                .remove::<BatteryProvider, _>(&obj_path)
                .await;
        }

        if notify_bluez
            && let Err(err) = self
                .conn
                .call_method(
                    Some(BLUEZ_SERVICE),
                    adapter_path.as_ref(),
                    Some(BATTERY_PROVIDER_MANAGER_IFACE),
                    "UnregisterBatteryProvider",
                    &entry.provider_root.as_ref(),
                )
                .await
            && !is_missing_bluez_error(&err)
        {
            log_warn!(
                "UnregisterBatteryProvider({}) failed: {}",
                adapter_path.as_str(),
                err
            );
        }

        let _ = self
            .conn
            .object_server()
            .remove::<zbus::fdo::ObjectManager, _>(&entry.provider_root)
            .await;
    }

    pub async fn clear_all(&mut self, notify_bluez: bool) {
        let paths: Vec<OwnedObjectPath> = self.adapters.keys().cloned().collect();
        for adapter_path in paths {
            self.unregister_adapter(&adapter_path, notify_bluez).await;
        }
    }
}

pub fn is_missing_bluez_error(err: &zbus::Error) -> bool {
    match err {
        zbus::Error::MethodError(name, _, _) => matches!(
            name.as_str(),
            "org.freedesktop.DBus.Error.ServiceUnknown"
                | "org.freedesktop.DBus.Error.NameHasNoOwner"
                | "org.freedesktop.DBus.Error.UnknownObject"
                | "org.freedesktop.DBus.Error.UnknownInterface"
        ),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_bluez_paths_to_per_adapter_provider_paths() {
        let adapter = ObjectPath::try_from("/org/bluez/hci0").unwrap();
        let root = adapter_provider_root(&adapter).unwrap();
        assert_eq!(root.as_str(), "/org/airpods_battery/hci0");

        let device = ObjectPath::try_from("/org/bluez/hci0/dev_CC_22_FE_5A_87_F3").unwrap();
        let obj = device_provider_path(&root.as_ref(), &device).unwrap();
        assert_eq!(
            obj.as_str(),
            "/org/airpods_battery/hci0/dev_CC_22_FE_5A_87_F3"
        );

        let root_only = ObjectPath::try_from("/").unwrap();
        assert_eq!(adapter_provider_root(&root_only), None);
        assert_eq!(device_provider_path(&root.as_ref(), &root_only), None);
    }

    #[test]
    fn recognizes_missing_bluez_errors() {
        let missing = zbus::Error::MethodError(
            "org.freedesktop.DBus.Error.ServiceUnknown"
                .try_into()
                .unwrap(),
            None,
            zbus::Message::method_call("/", "Ping")
                .unwrap()
                .build(&())
                .unwrap(),
        );
        assert!(is_missing_bluez_error(&missing));

        let other = zbus::Error::MethodError(
            "org.freedesktop.DBus.Error.AccessDenied"
                .try_into()
                .unwrap(),
            None,
            zbus::Message::method_call("/", "Ping")
                .unwrap()
                .build(&())
                .unwrap(),
        );
        assert!(!is_missing_bluez_error(&other));
    }
}
