# IMU Monitor

The app connects to the ESP32 over Bluetooth LE by default. Use the connection
menu in the app bar to switch to USB serial; USB serial uses 115200 baud for the
current ESP32 sketch.

The BLE connection scans for service
`4fafc201-1fb5-459e-8fcc-c5c9c331914b` and subscribes to characteristic
`beb5483e-36e1-4688-b7f5-ea07361b26a8`. The characteristic should notify a
comma-separated record in this order:

```text
ax,ay,az,gx,gy,gz[,hax,hay,haz]
```

Acceleration is displayed in m/s². Gyroscope values from the sketch are
transmitted in degrees/second and converted to radians/second for display.
The optional last three values are the High-G accelerometer in g; without
them the High-G graph stays empty.

The ESP32 sketch that sends this format is
[`firmware/esp_imu/esp_imu.ino`](firmware/esp_imu/esp_imu.ino). Open it in
Arduino IDE with the Espressif esp32 boards package installed.
The BLE package is configured for its personal, nonprofit, or educational
license tier; commercial use requires the package's commercial license.

## High-G serial data

The app's High-G graph reads values in g from `HighG [g] X:... Y:... Z:...`
within each newline-terminated serial record. For example:

```text
LowG [g] X:0.01 Y:0.02 Z:0.99 | HighG [g] X:12.5 Y:-30.0 Z:280.0 | Gyro [dps] X:0.3 Y:-0.4 Z:-0.1
```

Over BLE, High-G values arrive as the optional last three CSV fields described
above. The ESP32 firmware must initialize and read the LSM6DSV320X dedicated
High-G accelerometer; the app cannot configure that sensor channel over BLE.

## Tabs, concussion warning, and settings

The app has two tabs:

- **Live sensor output** shows the connection status, current readings, and
  graphs.
- **Settings** holds the options below. They are saved between launches.

When the overall High-G acceleration (X, Y, and Z combined) goes above the
warning level, a "Possible concussion detected!" banner appears on both tabs
and stays until dismissed. It is a simple threshold, not a medical test.

| Setting | Options | Effect |
|---|---|---|
| Haptic feedback | On / off | Vibrates the phone or tablet when the warning triggers. Desktop computers cannot vibrate. |
| Strength | Light / medium / strong | How hard the vibration is. |
| Concussion detection sensitivity | Low / medium / high | Warning level of 75 g, 50 g, or 25 g. Higher sensitivity warns at lighter impacts. |

## Connecting, reconnecting, and sleep

**The app** searches for the ESP32 over Bluetooth for up to 5 minutes when it
opens, and again for 5 minutes whenever the connection is lost. A failed
connection attempt does not end the search. After 5 minutes with nothing
connected it stops; the refresh button on the status line (**Search again**)
starts a new search, as does choosing the connection type again.

While searching, the app starts a fresh scan every 15 seconds rather than
leaving one scan running. It treats the connection as lost when the system
reports it, or when the ESP32 has sent nothing for about 7 seconds, and
disconnects cleanly before searching again. Each status change is also printed
to the `flutter run` console, prefixed with `[Bluetooth]`.

USB serial needs a computer: the serial library has no iOS version, and phones
generally do not let apps open serial ports. On those devices the app says so
and Bluetooth LE is the way to connect.

**The board** saves power with deep sleep. It goes to sleep after:

- 5 minutes with no app connected, or
- 5 minutes without movement (no change above 0.05 g on any low-g axis),
  whether or not an app is connected.

While asleep, the board wakes for a moment every 5 seconds, checks the low-g
accelerometer, and starts up fully only if it has been moved since it fell
asleep. Bluetooth is off during sleep, so the app sees the connection drop and
searches for the board again.

The board stays awake while a computer is connected by USB, so USB serial mode
and sketch uploads keep working. If the board is asleep when you want to upload
a sketch, move it to wake it, or hold **BOOT** while plugging it in.

The times and the movement threshold are the constants under "Power saving" at
the top of [`firmware/esp_imu/esp_imu.ino`](firmware/esp_imu/esp_imu.ino).
# app1
# app1
# app1
