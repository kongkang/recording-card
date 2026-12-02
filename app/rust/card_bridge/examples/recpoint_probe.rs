//! Run against a single, already provisioned RECPOINT NOTE.
use btleplug::api::{Central as _, Manager as _, Peripheral as _, ScanFilter};
use btleplug::platform::Manager;
use reai_ext_sdk::RecorderSdkDriver;
use reai_recpoint_sdk::RecpointDriver;
use std::time::Duration;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let adapter = Manager::new()
        .await?
        .adapters()
        .await?
        .into_iter()
        .next()
        .ok_or("no adapter")?;
    adapter.start_scan(ScanFilter::default()).await?;
    tokio::time::sleep(Duration::from_secs(7)).await;
    adapter.stop_scan().await?;
    let mut candidates = Vec::new();
    for peripheral in adapter.peripherals().await? {
        if let Some(props) = peripheral.properties().await? {
            if RecpointDriver.matches_advertisement(
                props.local_name.as_deref(),
                &props.services,
                &props.manufacturer_data,
            ) {
                candidates.push((peripheral, props.local_name.unwrap()));
            }
        }
    }
    if candidates.len() != 1 {
        return Err(format!("Expected one RECPOINT NOTE, found {}", candidates.len()).into());
    }
    let (peripheral, name) = candidates.pop().unwrap();
    let device = RecpointDriver.connect(peripheral, name).await?;
    println!("GATT connected");
    let snapshot = device.snapshot().await;
    if snapshot.is_ok() {
        let files = device.list_files().await;
        match files {
            Ok(files) => {
                println!("{} recording(s)", files.len());
                if let Some(name) = std::env::args().nth(1) {
                    let dir = std::env::args().nth(2).ok_or("missing output directory")?;
                    let saved = device.download_file(&name, &dir).await;
                    println!("download {:?}", saved.map(|s| s.bytes_written));
                }
                for file in files {
                    println!("{} {} bytes", file.name, file.size);
                }
            }
            Err(e) => eprintln!("directory failed: {e}"),
        }
    }
    device.disconnect().await?;
    let snapshot = snapshot?;
    println!(
        "FW {} battery {:?} storage {:?} recording {}",
        snapshot.fw_version, snapshot.battery.level, snapshot.storage, snapshot.record.is_recording
    );
    Ok(())
}
