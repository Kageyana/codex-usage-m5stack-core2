# Codex Usage Display for M5Stack Core2

Display Codex account usage on an M5Stack Core2 (320x240) connected to a Windows PC by USB-C.

The PC keeps Codex authentication local. A PowerShell bridge launches `codex app-server`, reads `account/rateLimits/read`, converts the result into a compact JSON message, and sends it over the Core2 USB serial port.

## Displayed values

- 5-hour limit: remaining percent and reset time
- Weekly limit: remaining percent and reset time
- Credits: balance or unlimited status when reported by Codex
- Plan type
- PC CPU and up to two GPU temperatures and power readings, plus PSU output
- USB / stale-data status

The bridge identifies windows by `windowDurationMins` rather than assuming that `primary` always means 5 hours and `secondary` always means weekly. Current known values are 300 minutes for 5 hours and 10080 minutes for 7 days.

## Repository layout

```text
firmware/                   PlatformIO project for M5Stack Core2
  platformio.ini
  src/main.cpp
bridge/                     Windows-side PowerShell bridge
  codex_usage_bridge.ps1
  pc_sensors.ps1
  run_bridge.ps1
tests/
  test_bridge.ps1
```

## Requirements

### PC

- Windows 11
- Codex CLI or Codex Desktop for Windows installed and signed in
- Windows PowerShell 5.1 or PowerShell 7
- USB data cable

### M5Stack Core2

- PlatformIO / VS Code
- M5Unified
- ArduinoJson

Dependencies are installed automatically by PlatformIO from `firmware/platformio.ini`.

## 1. Flash the Core2

Open the `firmware` directory in PlatformIO and run Upload.

CLI example:

```powershell
cd firmware
pio run -t upload
```

After flashing and rebooting, the Core2 should show the `CODEX USAGE` screen with `OFFLINE` status even when the PC bridge is stopped. The USB serial baud rate is 115200.

## 2. Check the PC bridge

The bridge uses Windows PowerShell and .NET's built-in serial support; it has no Python package dependencies. If you installed the Codex CLI, check it with:

```powershell
codex --version
```

If `codex` is not on PATH, the bridge also checks the per-user Codex Desktop installation and registered Windows app package. You can pass the full path to `codex.exe` with `-CodexBin` to select a specific installation.

## 3. Test the display without Codex

The bridge can auto-detect common Core2 USB serial chips. Select the Core2's USB serial device in Device Manager if you need to specify a port. The COM number in these examples is illustrative.

```powershell
.\bridge\run_bridge.ps1 -Demo
```

If port detection does not select the Core2, specify its COM port (COM numbers vary by PC):

```powershell
.\bridge\run_bridge.ps1 -Demo -Port COM6
```

Press either outer touch button (A or C) to cycle between the example Codex usage and PC sensor screens.

## 4. Run with real Codex data

```powershell
.\bridge\run_bridge.ps1 -Port COM6
```

Default refresh interval is 30 seconds. To use 60 seconds:

```powershell
.\bridge\run_bridge.ps1 -Port COM6 -Interval 60
```

The bridge keeps running when the M5Stack is unplugged and retries the serial connection automatically. USB disconnects are detected by the one-second heartbeat, the serial port is closed, and the bridge waits for the port to return.

Stop it with `Ctrl+C`.

The first normal launch registers **Codex Usage M5Stack Core2** in Windows Task Scheduler. It starts the bridge 30 seconds after the current user signs in. The task uses the bridge arguments from that first run and allows it to keep running without a time limit. You can disable it in Task Scheduler. Start the bridge with `-NoStartupRegistration` for a manual run without creating the task. Demo runs skip registration.

The bridge performs the app-server handshake and calls:

```text
initialize
initialized
account/rateLimits/read
```

No Codex token is stored on the Core2.

If Codex App Server stops or a rate-limit request fails, the bridge closes that process, resolves the current Codex executable again, and repeats the `initialize` / `initialized` handshake after a short retry delay. The serial connection and heartbeat continue while App Server recovery is in progress.

## 5. Show PC temperature and power

Upload the current firmware to the Core2 and restart the bridge. Either outer touch button (A or C) cycles between `CODEX USAGE` and `PC SENSORS`. The sensor screen shows both GPUs on the top row, with the CPU and PSU output below. The bridge checks for new sensor values about every five seconds and displays missing values as `--`.

Each CPU and GPU tile shows its temperature, power, and the lowest and highest temperatures received since the Core2 started. Its background shifts from blue at the recorded minimum through amber to red at the recorded maximum, easing into each new color over about 0.6 seconds. It stays gray when a current reading is missing or both extremes are equal. The PSU tile uses a fixed color and shows output in watts.

In HWiNFO64's sensor settings, enable Gadget reporting and select **Report value in Gadget** for each desired reading. The bridge reads the running app's published values directly. Select CPU package temperature, the GPU memory junction temperature or core temperature, and the PSU's output reading. The GPU tile shows `MEM` when it uses the memory junction temperature and resets its recorded range if the reading switches between memory and core.

For an optional CSV source, use **Start Logging** and save the file as `hwinfo-sensors.csv` in this repository, or pass its path with `-HwinfoLog 'C:\path\to\sensors.csv'`. Use a logging interval under 30 seconds. For GPU readings in the CSV, use labels such as `GPU 0 Temperature` and `GPU 0 Power`, or the corresponding `GPU 1` labels. The bridge uses NVIDIA driver data for GPU readings unavailable from Gadget reporting or the CSV. The Corsair `PSU Power` and `PSU Power Out` labels are supported for PSU output, as is the alias `PSU Output Power`.

## Serial JSON format

One JSON object is sent per line. Example:

```json
{
  "type":"codex_usage",
  "ok":true,
  "updated":"14:27:12",
  "plan":"plus",
  "fiveHour":{
    "available":true,
    "remainingPercent":82,
    "usedPercent":18,
    "resetAt":1789288920,
    "resetText":"18:34",
    "resetInText":"4h 6m"
  },
  "weekly":{
    "available":true,
    "remainingPercent":63,
    "usedPercent":37,
    "resetAt":1789728000,
    "resetText":"09/21 05:00",
    "resetInText":"2d 14h"
  },
  "credits":{
    "available":true,
    "unlimited":false,
    "balance":"1240"
  }
}
```

The bridge sends PC sensor readings in a separate message with nullable Celsius and watt fields. The optional GPU `temperatureKind` distinguishes memory junction from core temperature.

```json
{"type":"pc_sensors","cpu":{"temperatureC":52,"powerW":47.6},"gpu0":{"temperatureC":76,"temperatureKind":"memory","powerW":39.2},"gpu1":null,"psuOutputW":158.9}
```

## Notes

Codex may not always report both rolling windows. When the 5-hour window is absent, the Core2 displays `Not reported by Codex` instead of guessing a value.

Credits balance is rounded to the nearest integer for display. A missing or invalid balance is shown as `--`.

The Core2 draws the fixed layout on startup, after waking, and on page changes. On later updates it redraws only the affected rows to reduce display flicker.

The bridge sends a one-second heartbeat independently of the Codex refresh interval. Codex usage is read every 30 seconds by default. When the Core2 is offline, the LCD is asleep by default; the next heartbeat or usage message wakes the LCD and redraws the display. The firmware also reinitializes its UART after several seconds without received data so a USB unplug/replug can recover without pressing the hardware reset button. Set `SLEEP_DISPLAY_ON_DISCONNECT` to `false` in `firmware/src/main.cpp` to keep the LCD visible while disconnected. `POWER_OFF_ON_DISCONNECT` defaults to `false`; set it to `true` if the previous disconnect behavior (show a short message and power off the Core2) is desired.

## Verification

Run the bridge payload checks locally with:

```powershell
powershell -NoProfile -File tests\test_bridge.ps1
```

Firmware compilation can be checked locally with `pio run -d firmware`.

This project intentionally talks to the local Codex app-server instead of reading OAuth files directly.
