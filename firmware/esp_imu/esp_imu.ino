// ESP32 firmware for the IMU Monitor app.
//
// Reads the LSM6DSV320X over SPI and sends every reading two ways, so the app
// works in either connection mode:
//
//   Bluetooth LE: one notification per reading,
//     ax,ay,az,gx,gy,gz,hax,hay,haz
//     (low-g in m/s^2, gyro in degrees/second, high-g in g)
//
//   USB serial at 115200: one text line per reading,
//     LowG [g] X:.. Y:.. Z:.. | HighG [g] X:.. Y:.. Z:.. | Gyro [dps] X:.. Y:.. Z:..
//
// The high-g values are the strongest sample since the previous reading, so
// short impacts are not missed between sends.
//
// Power saving: the board goes into deep sleep after 5 minutes with no app
// connected, or after 5 minutes without movement. While asleep it wakes for a
// moment every few seconds to check the accelerometer, and starts up fully
// again once it has been moved. It stays awake while a computer is connected
// by USB.

#include <SPI.h>
#include <math.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include "driver/gpio.h"
#include "esp_sleep.h"

// The board's built-in USB port (ESP32-C3/S3/C6). Using it by name makes the
// USB output work whatever "USB CDC On Boot" is set to in Arduino IDE: the
// core only creates this object itself when that setting is Enabled.
#if !ARDUINO_USB_CDC_ON_BOOT
HWCDC HWCDCSerial;
#endif
#define USB_SERIAL HWCDCSerial

// ---------- Bluetooth (must match BleSensorService in the app) ----------
#define SERVICE_UUID        "4fafc201-1fb5-459e-8fcc-c5c9c331914b"
#define CHARACTERISTIC_UUID "beb5483e-36e1-4688-b7f5-ea07361b26a8"

const uint32_t SEND_INTERVAL_MS = 20;  // 50 readings per second

// ---------- Power saving ----------
// Deep sleep starts after this long with no app connected...
const uint32_t NO_APP_TIMEOUT_MS = 5UL * 60UL * 1000UL;
// ...or after this long without movement, whether or not an app is connected.
const uint32_t STILL_TIMEOUT_MS = 5UL * 60UL * 1000UL;
// A change larger than this on any low-g axis counts as movement.
const float STILL_THRESHOLD_G = 0.05f;
// While asleep, the board wakes this often to check for movement.
const uint32_t SLEEP_CHECK_INTERVAL_S = 5;
// Stay awake while a computer is connected by USB, so USB serial mode and
// sketch uploads keep working.
const bool STAY_AWAKE_ON_USB = true;

BLEServer* bleServer = nullptr;
BLECharacteristic* imuChar = nullptr;
volatile bool deviceConnected = false;
bool wasConnected = false;

class ServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer*) override { deviceConnected = true; }
  void onDisconnect(BLEServer*) override { deviceConnected = false; }
};

// ---------- Sensor (LSM6DSV320X over SPI) ----------
const int SCK_PIN = 4;
const int MISO_PIN = 5;
const int MOSI_PIN = 6;
const int CS_PIN = 7;

const uint8_t WHO_AM_I    = 0x0F;
const uint8_t CTRL1       = 0x10;
const uint8_t CTRL2       = 0x11;
const uint8_t CTRL3       = 0x12;
const uint8_t CTRL6       = 0x15;
const uint8_t CTRL8       = 0x17;
const uint8_t OUTX_L_G    = 0x22;   // gyro, then low-g accel
const uint8_t OUTX_L_A    = 0x28;   // low-g accel
const uint8_t OUTX_L_A_HG = 0x34;   // high-g accel
const uint8_t CTRL2_XL_HG = 0x4D;
const uint8_t CTRL1_XL_HG = 0x4E;

const float STANDARD_GRAVITY = 9.80665f;

void writeRegister(uint8_t reg, uint8_t value) {
  SPI.beginTransaction(SPISettings(1000000, MSBFIRST, SPI_MODE0));
  digitalWrite(CS_PIN, LOW);
  SPI.transfer(reg & 0x7F);
  SPI.transfer(value);
  digitalWrite(CS_PIN, HIGH);
  SPI.endTransaction();
}

uint8_t readRegister(uint8_t reg) {
  SPI.beginTransaction(SPISettings(1000000, MSBFIRST, SPI_MODE0));
  digitalWrite(CS_PIN, LOW);
  SPI.transfer(reg | 0x80);
  uint8_t value = SPI.transfer(0x00);
  digitalWrite(CS_PIN, HIGH);
  SPI.endTransaction();
  return value;
}

void readRegisters(uint8_t startReg, uint8_t* buffer, int count) {
  SPI.beginTransaction(SPISettings(1000000, MSBFIRST, SPI_MODE0));
  digitalWrite(CS_PIN, LOW);
  SPI.transfer(startReg | 0x80);
  for (int i = 0; i < count; i++) buffer[i] = SPI.transfer(0x00);
  digitalWrite(CS_PIN, HIGH);
  SPI.endTransaction();
}

int16_t toInt16(uint8_t lowByte, uint8_t highByte) {
  return (int16_t)((highByte << 8) | lowByte);
}

bool sensorReady = false;
uint8_t lastWhoAmI = 0;

void setupSensorBus() {
  pinMode(CS_PIN, OUTPUT);
  digitalWrite(CS_PIN, HIGH);
  SPI.begin(SCK_PIN, MISO_PIN, MOSI_PIN, CS_PIN);
}

// Returns false when the sensor does not answer, so the caller can retry.
bool setupSensor() {
  lastWhoAmI = readRegister(WHO_AM_I);
  if (lastWhoAmI != 0x73) return false;

  writeRegister(CTRL3, 0x44);        // BDU + auto-increment
  writeRegister(CTRL8, 0x00);        // low-g accel +/-2 g
  writeRegister(CTRL6, 0x0C);        // gyro +/-2000 dps
  writeRegister(CTRL1, 0x06);        // low-g accel 120 Hz, high-performance
  writeRegister(CTRL2, 0x06);        // gyro 120 Hz, high-performance
  writeRegister(CTRL2_XL_HG, 0x00);  // high-g self-test off
  writeRegister(CTRL1_XL_HG, 0xA4);  // high-g on, 960 Hz, +/-320 g
  delay(100);
  USB_SERIAL.println("Sensor configured.");
  return true;
}

// Retries the sensor once a second and tells the app what is wrong, so a
// loose sensor wire shows up as a message instead of a board that never
// appears over Bluetooth.
void retrySensor() {
  static uint32_t lastTry = 0;
  if (millis() - lastTry < 1000) return;
  lastTry = millis();

  sensorReady = setupSensor();
  if (sensorReady) return;

  // 0x00 or 0xFF usually means no answer at all (wiring or power).
  char msg[64];
  int len = snprintf(msg, sizeof(msg),
                     "Sensor not detected (WHO_AM_I=0x%02X, expected 0x73)",
                     lastWhoAmI);
  USB_SERIAL.println(msg);
  if (deviceConnected) {
    imuChar->setValue((uint8_t*)msg, len);
    imuChar->notify();
  }
}

// Low-g acceleration in m/s^2, gyroscope in degrees/second.
void readImu(float& ax, float& ay, float& az,
             float& gx, float& gy, float& gz) {
  uint8_t d[12];
  readRegisters(OUTX_L_G, d, 12);

  // Gyro: +/-2000 dps => 0.070 dps/LSB
  gx = toInt16(d[0], d[1]) * 0.070f;
  gy = toInt16(d[2], d[3]) * 0.070f;
  gz = toInt16(d[4], d[5]) * 0.070f;

  // Low-g accel: +/-2 g => 0.000061 g/LSB, then g -> m/s^2
  const float accelScale = 0.000061f * STANDARD_GRAVITY;
  ax = toInt16(d[6],  d[7])  * accelScale;
  ay = toInt16(d[8],  d[9])  * accelScale;
  az = toInt16(d[10], d[11]) * accelScale;
}

// High-g acceleration in g. +/-320 g => 0.010417 g/LSB
void readHighG(float& hx, float& hy, float& hz) {
  uint8_t d[6];
  readRegisters(OUTX_L_A_HG, d, 6);
  hx = toInt16(d[0], d[1]) * 0.010417f;
  hy = toInt16(d[2], d[3]) * 0.010417f;
  hz = toInt16(d[4], d[5]) * 0.010417f;
}

// Strongest high-g sample since the last send, so short impacts aren't missed.
float peakHx = 0, peakHy = 0, peakHz = 0, peakMag2 = -1;

void trackHighGPeak() {
  float hx, hy, hz;
  readHighG(hx, hy, hz);
  float mag2 = hx * hx + hy * hy + hz * hz;
  if (mag2 > peakMag2) {
    peakHx = hx; peakHy = hy; peakHz = hz; peakMag2 = mag2;
  }
}

// Sends one reading over USB in the text format the app's USB serial mode
// reads: low-g and high-g in g, gyro in degrees/second.
void sendOverUsb(float ax, float ay, float az,
                 float gx, float gy, float gz) {
  char line[160];
  int len = snprintf(
      line, sizeof(line),
      "LowG [g] X:%.3f Y:%.3f Z:%.3f | HighG [g] X:%.2f Y:%.2f Z:%.2f | "
      "Gyro [dps] X:%.1f Y:%.1f Z:%.1f\n",
      ax / STANDARD_GRAVITY, ay / STANDARD_GRAVITY, az / STANDARD_GRAVITY,
      peakHx, peakHy, peakHz, gx, gy, gz);
  // Send whole lines only. When nothing is reading the USB port the buffer
  // fills up and lines are skipped, so the loop (and Bluetooth) never stalls.
  if (USB_SERIAL.availableForWrite() >= len) {
    USB_SERIAL.write((const uint8_t*)line, len);
  }
}

// ---------- Power saving ----------

// The low-g reading when the board fell asleep, in raw sensor units. RTC
// memory keeps these through deep sleep.
RTC_DATA_ATTR bool sleepRefValid = false;
RTC_DATA_ATTR int16_t sleepRefX = 0;
RTC_DATA_ATTR int16_t sleepRefY = 0;
RTC_DATA_ATTR int16_t sleepRefZ = 0;

// On the +/-2 g range one raw unit is 0.000061 g.
const int32_t STILL_THRESHOLD_RAW = (int32_t)(STILL_THRESHOLD_G / 0.000061f);

uint32_t lastAppSeenMs = 0;
uint32_t lastMovementMs = 0;
float stillRefX = 0, stillRefY = 0, stillRefZ = 0;

void readLowGRaw(int16_t& x, int16_t& y, int16_t& z) {
  uint8_t d[6];
  readRegisters(OUTX_L_A, d, 6);
  x = toInt16(d[0], d[1]);
  y = toInt16(d[2], d[3]);
  z = toInt16(d[4], d[5]);
}

// Restarts the no-movement countdown whenever the low-g reading (m/s^2)
// changes by more than the threshold on any axis.
void trackMovement(float ax, float ay, float az) {
  const float threshold = STILL_THRESHOLD_G * STANDARD_GRAVITY;
  if (fabsf(ax - stillRefX) > threshold ||
      fabsf(ay - stillRefY) > threshold ||
      fabsf(az - stillRefZ) > threshold) {
    stillRefX = ax;
    stillRefY = ay;
    stillRefZ = az;
    lastMovementMs = millis();
  }
}

// The sensor keeps running while the ESP32 is off. Holding its bus pins at
// fixed levels stops noise on floating pins from looking like commands.
void holdSensorPins() {
  SPI.end();
  const int pins[] = {CS_PIN, SCK_PIN, MOSI_PIN};
  const int levels[] = {HIGH, LOW, LOW};
  for (int i = 0; i < 3; i++) {
    pinMode(pins[i], OUTPUT);
    digitalWrite(pins[i], levels[i]);
    gpio_hold_en((gpio_num_t)pins[i]);
  }
  gpio_deep_sleep_hold_en();
}

void releaseSensorPins() {
  gpio_deep_sleep_hold_dis();
  gpio_hold_dis((gpio_num_t)CS_PIN);
  gpio_hold_dis((gpio_num_t)SCK_PIN);
  gpio_hold_dis((gpio_num_t)MOSI_PIN);
}

// Deep sleep until the next movement check. This never returns: waking from
// deep sleep restarts the sketch from setup().
void sleepUntilNextCheck() {
  holdSensorPins();
  esp_sleep_enable_timer_wakeup((uint64_t)SLEEP_CHECK_INTERVAL_S * 1000000ULL);
  esp_deep_sleep_start();
}

// Puts the sensor into its low-power mode and the board into deep sleep.
void goToSleep(const char* reason) {
  USB_SERIAL.print("Going to sleep: ");
  USB_SERIAL.println(reason);

  // Tell the app straight away, rather than leaving it to notice the silence.
  if (deviceConnected && bleServer != nullptr) {
    bleServer->disconnect(bleServer->getConnId());
  }
  delay(200);

  sleepRefValid = sensorReady;
  if (sensorReady) {
    readLowGRaw(sleepRefX, sleepRefY, sleepRefZ);
    // Only the low-g accelerometer stays on. High-g goes off first, because
    // it needs the low-g accelerometer at full power.
    writeRegister(CTRL1_XL_HG, 0x00);  // high-g off
    writeRegister(CTRL2, 0x00);        // gyro off
    writeRegister(CTRL1, 0x43);        // low-g: low-power mode 1, 15 Hz
  }
  sleepUntilNextCheck();
}

// Called at the start of every boot. When the board has only woken for a
// movement check and has not been moved, it goes straight back to sleep
// without starting Bluetooth.
void sleepAgainUnlessMoved() {
  if (esp_sleep_get_wakeup_cause() != ESP_SLEEP_WAKEUP_TIMER) return;
  // Without a reference or a sensor there is nothing to compare: start up.
  if (!sleepRefValid || readRegister(WHO_AM_I) != 0x73) return;

  int16_t x, y, z;
  readLowGRaw(x, y, z);
  bool moved = abs(x - sleepRefX) > STILL_THRESHOLD_RAW ||
               abs(y - sleepRefY) > STILL_THRESHOLD_RAW ||
               abs(z - sleepRefZ) > STILL_THRESHOLD_RAW;
  if (!moved) sleepUntilNextCheck();
}

// Starts deep sleep once the board has gone long enough with no app
// connected or without movement.
void sleepWhenIdle() {
  uint32_t now = millis();
  if (STAY_AWAKE_ON_USB && HWCDC::isPlugged()) {
    // A computer is connected: both countdowns start afresh.
    lastAppSeenMs = now;
    lastMovementMs = now;
    return;
  }
  if (deviceConnected) lastAppSeenMs = now;

  if (now - lastAppSeenMs >= NO_APP_TIMEOUT_MS) {
    goToSleep("no app connected for 5 minutes.");
  } else if (sensorReady && now - lastMovementMs >= STILL_TIMEOUT_MS) {
    goToSleep("no movement for 5 minutes.");
  }
}

// ---------- Setup ----------
void setup() {
  releaseSensorPins();
  setupSensorBus();
  sleepAgainUnlessMoved();  // may go back to sleep and not return

  USB_SERIAL.setTxBufferSize(1024);
  USB_SERIAL.begin(115200);
  USB_SERIAL.setTxTimeoutMs(0);  // never wait on USB: skip output instead
  if (esp_sleep_get_wakeup_cause() == ESP_SLEEP_WAKEUP_TIMER) {
    USB_SERIAL.println("Woke up: the board was moved.");
  }

  // Bluetooth starts first so the board is always visible to the app, even
  // when the sensor is not answering.
  BLEDevice::init("ESP32");  // short name so the 128-bit UUID fits in the ad
  BLEDevice::setMTU(185);    // room for the 9-value record (~70 bytes)
  BLEServer* server = BLEDevice::createServer();
  bleServer = server;
  server->setCallbacks(new ServerCallbacks());

  BLEService* service = server->createService(SERVICE_UUID);
  imuChar = service->createCharacteristic(
      CHARACTERISTIC_UUID,
      BLECharacteristic::PROPERTY_READ | BLECharacteristic::PROPERTY_NOTIFY);
  imuChar->addDescriptor(new BLE2902());
  service->start();

  BLEAdvertising* adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(SERVICE_UUID);
  adv->setScanResponse(false);
  adv->setMinPreferred(0x0);
  BLEDevice::startAdvertising();
  USB_SERIAL.println("Advertising - open the app to connect.");

  sensorReady = setupSensor();
  lastAppSeenMs = millis();
  lastMovementMs = millis();
}

// ---------- Main loop ----------
void loop() {
  static uint32_t lastSend = 0;

  if (!sensorReady) {
    retrySensor();
  } else {
    trackHighGPeak();
  }

  if (sensorReady && millis() - lastSend >= SEND_INTERVAL_MS) {
    lastSend = millis();

    float ax, ay, az, gx, gy, gz;
    readImu(ax, ay, az, gx, gy, gz);
    trackMovement(ax, ay, az);

    if (deviceConnected) {
      // ax,ay,az (m/s^2), gx,gy,gz (dps), hax,hay,haz (g)
      char buf[96];
      int len = snprintf(buf, sizeof(buf),
                         "%.2f,%.2f,%.2f,%.1f,%.1f,%.1f,%.2f,%.2f,%.2f",
                         ax, ay, az, gx, gy, gz, peakHx, peakHy, peakHz);
      imuChar->setValue((uint8_t*)buf, len);
      imuChar->notify();
    }
    sendOverUsb(ax, ay, az, gx, gy, gz);
    peakMag2 = -1;  // start a new peak window
  }

  // Start advertising again after the app disconnects so it can reconnect.
  if (!deviceConnected && wasConnected) {
    delay(500);
    BLEDevice::startAdvertising();
    USB_SERIAL.println("Disconnected - advertising again.");
  }
  wasConnected = deviceConnected;

  sleepWhenIdle();
}
