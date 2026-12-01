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

#include <SPI.h>
#include <math.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>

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

BLECharacteristic* imuChar = nullptr;
volatile bool deviceConnected = false;
bool wasConnected = false;

class ServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer*) override { deviceConnected = true; }
  void onDisconnect(BLEServer*) override { deviceConnected = false; }
};

// ---------- Sensor (LSM6DSV320X over SPI) ----------
const int CS_PIN = 7;

const uint8_t WHO_AM_I    = 0x0F;
const uint8_t CTRL1       = 0x10;
const uint8_t CTRL2       = 0x11;
const uint8_t CTRL3       = 0x12;
const uint8_t CTRL6       = 0x15;
const uint8_t CTRL8       = 0x17;
const uint8_t OUTX_L_G    = 0x22;   // gyro, then low-g accel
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
  SPI.begin(4, 5, 6, CS_PIN);  // SCK=4, MISO=5, MOSI=6, CS=7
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

// ---------- Setup ----------
void setup() {
  USB_SERIAL.setTxBufferSize(1024);
  USB_SERIAL.begin(115200);
  USB_SERIAL.setTxTimeoutMs(0);  // never wait on USB: skip output instead

  // Bluetooth starts first so the board is always visible to the app, even
  // when the sensor is not answering.
  BLEDevice::init("ESP32");  // short name so the 128-bit UUID fits in the ad
  BLEDevice::setMTU(185);    // room for the 9-value record (~70 bytes)
  BLEServer* server = BLEDevice::createServer();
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

  setupSensorBus();
  sensorReady = setupSensor();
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
}
