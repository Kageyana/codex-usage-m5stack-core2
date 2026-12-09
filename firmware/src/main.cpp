#include <M5Unified.h>
#include <ArduinoJson.h>
#include <cmath>

namespace {
constexpr uint32_t SERIAL_BAUD = 115200;
constexpr uint32_t PC_DISCONNECT_AFTER_MS = 30000;
constexpr uint32_t SERIAL_RECOVERY_AFTER_MS = 5000;
constexpr uint32_t SERIAL_RECOVERY_INTERVAL_MS = 5000;
constexpr bool POWER_OFF_ON_DISCONNECT = false;
constexpr bool SLEEP_DISPLAY_ON_DISCONNECT = true;
constexpr uint8_t DISPLAY_BRIGHTNESS = 120;
constexpr int SCREEN_W = 320;
constexpr int SCREEN_H = 240;
constexpr int FIVE_HOUR_CARD_Y = 34;
constexpr int WEEKLY_CARD_Y = 108;
constexpr int SENSOR_COUNT = 3;
constexpr int TILE_W = 148;
constexpr int TILE_H = 87;
constexpr uint32_t TILE_TRANSITION_MS = 600;
constexpr uint32_t TILE_FRAME_INTERVAL_MS = 33;
constexpr int MISSING_TEMPERATURE = -32768;
constexpr const char* SENSOR_LABELS[SENSOR_COUNT] = {"GPU 0 CORE", "GPU 1 CORE", "CPU"};
constexpr const char* MEMORY_TEMPERATURE_LABELS[SENSOR_COUNT] = {"GPU 0 MEM", "GPU 1 MEM", "CPU"};
constexpr const char* SENSOR_KEYS[SENSOR_COUNT] = {"gpu0", "gpu1", "cpu"};

enum Page : uint8_t { PAGE_CODEX, PAGE_CLAUDE, PAGE_SENSORS, PAGE_COUNT };
constexpr const char* PAGE_TITLES[PAGE_COUNT] = {"CODEX USAGE", "CLAUDE USAGE", "PC SENSORS"};
constexpr const char* PAGE_SHORT_NAMES[PAGE_COUNT] = {"CODEX", "CLAUDE", "SENSORS"};
constexpr const char* PROVIDER_NAMES[2] = {"Codex", "Claude"};

struct WindowInfo {
  bool available = false;
  int remainingPercent = 0;
  String resetText = "--";
  String resetInText = "--";
};

struct SensorReading {
  int temperature = MISSING_TEMPERATURE;  // Tenths of a degree Celsius.
  int minimum = MISSING_TEMPERATURE;
  int maximum = MISSING_TEMPERATURE;
  bool memoryTemperature = false;
  String power = "-- W";

  bool operator!=(const SensorReading& other) const {
    return temperature != other.temperature || minimum != other.minimum ||
           maximum != other.maximum || memoryTemperature != other.memoryTemperature ||
           power != other.power;
  }
};

struct TileColorTransition {
  uint16_t from = 0;
  uint16_t target = 0;
  uint16_t visible = 0;
  uint32_t startedAt = 0;
};

struct ProviderUsage {
  bool valid = false;
  WindowInfo fiveHour;
  WindowInfo weekly;
  // Codex only.
  bool creditsAvailable = false;
  bool creditsUnlimited = false;
  String creditsBalance = "--";
  // Claude only: the model-specific weekly limit (Sonnet or Opus).
  String modelLabel = "MODEL WEEK";
  WindowInfo modelWeekly;
  String plan = "--";
  String updated = "--";
  String error = "Waiting for PC...";
};

struct UsageState {
  bool connected = false;
  ProviderUsage codex;
  ProviderUsage claude;
  SensorReading sensorReadings[SENSOR_COUNT];
  String psuOutput = "-- W";
  uint32_t lastRxMs = 0;
};

UsageState state;
UsageState renderedState;
TileColorTransition tileColors[SENSOR_COUNT];
M5Canvas tileCanvas(&M5.Display);
bool hasRenderedState = false;
bool displayAsleep = false;
Page currentPage = PAGE_CODEX;
String rxLine;

uint16_t colorForPercent(int percent) {
  if (percent <= 20) return TFT_RED;
  if (percent <= 40) return TFT_ORANGE;
  return TFT_GREEN;
}

void drawProgressBar(int x, int y, int w, int h, int percent, uint16_t color) {
  M5.Display.drawRoundRect(x, y, w, h, 4, TFT_DARKGREY);
  M5.Display.fillRoundRect(x + 2, y + 2, w - 4, h - 4, 3, TFT_BLACK);
  int inner = map(constrain(percent, 0, 100), 0, 100, 0, w - 4);
  if (inner > 0) {
    M5.Display.fillRoundRect(x + 2, y + 2, inner, h - 4, 3, color);
  }
}

bool windowEquals(const WindowInfo& lhs, const WindowInfo& rhs) {
  return lhs.available == rhs.available &&
         lhs.remainingPercent == rhs.remainingPercent &&
         lhs.resetText == rhs.resetText &&
         lhs.resetInText == rhs.resetInText;
}

void recoverSerialIfStale() {
  static uint32_t lastRecoveryMs = 0;
  const uint32_t now = millis();
  if (now - state.lastRxMs < SERIAL_RECOVERY_AFTER_MS) return;
  if (now - lastRecoveryMs < SERIAL_RECOVERY_INTERVAL_MS) return;

  // USB unplug/replug can leave the UART peripheral alive but no longer
  // receiving bytes. Reinitializing the UART is less disruptive than a full
  // ESP32 reset and allows the next bridge heartbeat to reconnect it.
  Serial.flush();
  Serial.end();
  delay(20);
  Serial.begin(SERIAL_BAUD);
  rxLine = "";
  lastRecoveryMs = now;
}

void drawWindowCardFrame(int y, const char* title) {
  M5.Display.drawRoundRect(8, y, 304, 68, 7, TFT_DARKGREY);
  M5.Display.setTextColor(TFT_WHITE, TFT_BLACK);
  M5.Display.setTextSize(2);
  M5.Display.setCursor(18, y + 8);
  M5.Display.print(title);
}

void drawWindowContent(int y, const WindowInfo& w, const char* provider) {
  // Keep the title and card frame intact; only clear the changing content.
  M5.Display.fillRect(16, y + 24, 288, 40, TFT_BLACK);
  M5.Display.fillRect(234, y + 4, 72, 23, TFT_BLACK);

  if (!w.available) {
    M5.Display.setTextSize(1);
    M5.Display.setTextColor(TFT_LIGHTGREY, TFT_BLACK);
    M5.Display.setCursor(18, y + 30);
    M5.Display.printf("Not reported by %s", provider);
    return;
  }

  uint16_t c = colorForPercent(w.remainingPercent);
  M5.Display.setTextColor(c, TFT_BLACK);
  M5.Display.setTextSize(2);
  M5.Display.setCursor(244, y + 7);
  M5.Display.printf("%d%%", w.remainingPercent);

  drawProgressBar(18, y + 31, 196, 12, w.remainingPercent, c);

  M5.Display.setTextSize(1);
  M5.Display.setTextColor(TFT_LIGHTGREY, TFT_BLACK);
  M5.Display.setCursor(18, y + 50);
  M5.Display.printf("reset in %s", w.resetInText.c_str());
  M5.Display.setTextSize(2);
  M5.Display.setCursor(178, y + 48);
  M5.Display.printf("%s", w.resetText.c_str());
}

void drawStaticLayout() {
  M5.Display.fillScreen(TFT_BLACK);
  M5.Display.setTextDatum(top_left);

  const uint16_t titleColor =
      currentPage == PAGE_CLAUDE ? M5.Display.color565(217, 119, 87) : TFT_CYAN;
  M5.Display.setTextColor(titleColor, TFT_BLACK);
  M5.Display.setTextSize(2);
  M5.Display.setCursor(10, 8);
  M5.Display.print(PAGE_TITLES[currentPage]);

  if (currentPage == PAGE_SENSORS) return;

  drawWindowCardFrame(FIVE_HOUR_CARD_Y, "5 HOUR LIMIT");
  drawWindowCardFrame(WEEKLY_CARD_Y, "WEEKLY LIMIT");

  M5.Display.drawRoundRect(8, 182, 304, 42, 7, TFT_DARKGREY);
  if (currentPage == PAGE_CODEX) {
    M5.Display.setTextSize(2);
    M5.Display.setTextColor(TFT_WHITE, TFT_BLACK);
    M5.Display.setCursor(18, 190);
    M5.Display.print("CREDITS");
  }
}

void drawConnectionStatus(bool connected) {
  M5.Display.setTextSize(1);
  M5.Display.fillRect(238, 6, 72, 20, TFT_BLACK);
  M5.Display.setTextColor(connected ? TFT_GREEN : TFT_RED, TFT_BLACK);
  M5.Display.setCursor(244, 11);
  M5.Display.print(connected ? "USB OK" : "OFFLINE");
}

void drawCreditsContent(const ProviderUsage& current) {
  M5.Display.fillRect(108, 185, 200, 24, TFT_BLACK);
  M5.Display.setTextSize(2);
  M5.Display.setTextColor(TFT_YELLOW, TFT_BLACK);
  M5.Display.setCursor(112, 188);
  if (current.creditsUnlimited) {
    M5.Display.print("UNLIMITED");
  } else {
    M5.Display.print(current.creditsAvailable ? current.creditsBalance : "--");
  }
}

void drawModelWeeklyContent(const ProviderUsage& current) {
  // The label comes from the bridge, so it is redrawn with the value.
  M5.Display.fillRect(12, 185, 296, 21, TFT_BLACK);
  M5.Display.setTextSize(2);
  M5.Display.setTextColor(TFT_WHITE, TFT_BLACK);
  M5.Display.setCursor(18, 190);
  M5.Display.print(current.modelLabel.substring(0, 11));
  const WindowInfo& w = current.modelWeekly;
  if (!w.available) {
    M5.Display.setTextColor(TFT_LIGHTGREY, TFT_BLACK);
    M5.Display.setCursor(166, 190);
    M5.Display.print("--");
    return;
  }
  M5.Display.setTextColor(colorForPercent(w.remainingPercent), TFT_BLACK);
  M5.Display.setCursor(166, 190);
  M5.Display.printf("%d%%", w.remainingPercent);
  M5.Display.setTextSize(1);
  M5.Display.setTextColor(TFT_LIGHTGREY, TFT_BLACK);
  M5.Display.setCursor(226, 194);
  M5.Display.printf("in %s", w.resetInText.c_str());
}

void drawFooterContent(const ProviderUsage& current) {
  M5.Display.fillRect(12, 206, 296, 17, TFT_BLACK);
  M5.Display.setTextSize(1);
  M5.Display.setTextColor(TFT_LIGHTGREY, TFT_BLACK);
  M5.Display.setCursor(18, 211);
  M5.Display.printf("Plan: %s", current.plan.c_str());
  M5.Display.setCursor(184, 211);
  M5.Display.printf("Updated: %s", current.updated.c_str());
}

const ProviderUsage* providerForPage(const UsageState& current) {
  if (currentPage == PAGE_CODEX) return &current.codex;
  if (currentPage == PAGE_CLAUDE) return &current.claude;
  return nullptr;
}

void drawBottomLine(const UsageState& current) {
  M5.Display.fillRect(8, 225, 304, 15, TFT_BLACK);
  M5.Display.setTextSize(1);
  M5.Display.setCursor(10, 228);
  const ProviderUsage* provider = providerForPage(current);
  if (provider && !provider->valid && provider->error.length() > 0) {
    M5.Display.setTextColor(TFT_RED, TFT_BLACK);
    M5.Display.print(provider->error.substring(0, 48));
  } else {
    const int prev = (currentPage + PAGE_COUNT - 1) % PAGE_COUNT;
    const int next = (currentPage + 1) % PAGE_COUNT;
    M5.Display.setTextColor(TFT_LIGHTGREY, TFT_BLACK);
    M5.Display.printf("< A: %s", PAGE_SHORT_NAMES[prev]);
    char right[24];
    snprintf(right, sizeof(right), "C: %s >", PAGE_SHORT_NAMES[next]);
    M5.Display.setCursor(310 - 6 * static_cast<int>(strlen(right)), 228);
    M5.Display.print(right);
  }
}

String formatTemperature(int tenths) {
  if (tenths == MISSING_TEMPERATURE) return "--";
  return String(tenths / 10.0f, 1);
}

uint16_t blendTileColor(uint16_t from, uint16_t to, float fraction) {
  const int red = std::lround((from >> 11) * (1 - fraction) + (to >> 11) * fraction);
  const int green = std::lround(((from >> 5) & 63) * (1 - fraction) + ((to >> 5) & 63) * fraction);
  const int blue = std::lround((from & 31) * (1 - fraction) + (to & 31) * fraction);
  return (red << 11) | (green << 5) | blue;
}

uint16_t temperatureTileColor(const SensorReading& reading) {
  if (reading.temperature == MISSING_TEMPERATURE || reading.minimum == reading.maximum) {
    return M5.Display.color565(39, 49, 61);
  }

  const uint16_t cold = M5.Display.color565(23, 65, 121);
  const uint16_t warm = M5.Display.color565(118, 77, 18);
  const uint16_t hot = M5.Display.color565(141, 34, 43);
  const float position = static_cast<float>(reading.temperature - reading.minimum) /
                         (reading.maximum - reading.minimum);
  return position < 0.5f ? blendTileColor(cold, warm, 2 * position)
                         : blendTileColor(warm, hot, 2 * position - 1);
}

void drawSensorTile(int index, const char* label, uint16_t color, const String& value,
                    const SensorReading* reading = nullptr) {
  const int x = 8 + (index % 2) * (TILE_W + 8);
  const int y = 34 + (index / 2) * (TILE_H + 8);
  const bool buffered = tileCanvas.getBuffer() != nullptr;
  lgfx::LGFXBase& display = buffered ? static_cast<lgfx::LGFXBase&>(tileCanvas)
                                    : static_cast<lgfx::LGFXBase&>(M5.Display);
  const int drawX = buffered ? 0 : x;
  const int drawY = buffered ? 0 : y;
  display.startWrite();
  if (buffered) display.fillScreen(TFT_BLACK);
  display.fillRoundRect(drawX, drawY, TILE_W, TILE_H, 8, color);
  display.setTextColor(TFT_WHITE, color);
  display.setTextSize(1);
  display.setCursor(drawX + 10, drawY + 9);
  display.print(label);
  display.setTextSize(value.length() <= 7 ? 3 : 2);
  display.setCursor(drawX + 10, drawY + (reading ? 23 : 32));
  display.print(value);
  if (reading) {
    display.setTextSize(2);
    display.setCursor(drawX + 10, drawY + 48);
    display.print(reading->power);
    display.setTextSize(1);
    display.setCursor(drawX + 10, drawY + 72);
    display.print("MIN " + formatTemperature(reading->minimum));
    display.setCursor(drawX + 79, drawY + 72);
    display.print("MAX " + formatTemperature(reading->maximum));
  }
  display.endWrite();
  if (buffered) tileCanvas.pushSprite(x, y);
}

void drawTemperatureTile(int index) {
  const auto& reading = state.sensorReadings[index];
  const char* label = reading.memoryTemperature ? MEMORY_TEMPERATURE_LABELS[index] : SENSOR_LABELS[index];
  drawSensorTile(index, label, tileColors[index].visible,
                 formatTemperature(reading.temperature) + " C", &reading);
}

void animateTemperatureTiles() {
  static uint32_t lastFrame = 0;
  const uint32_t now = millis();
  if (now - lastFrame < TILE_FRAME_INTERVAL_MS) return;
  lastFrame = now;

  for (int index = 0; index < SENSOR_COUNT; ++index) {
    auto& color = tileColors[index];
    if (color.visible == color.target) continue;
    const float elapsed = static_cast<float>(now - color.startedAt) / TILE_TRANSITION_MS;
    const float progress = min(1.0f, elapsed);
    const float eased = progress * progress * (3 - 2 * progress);
    const uint16_t next = blendTileColor(color.from, color.target, eased);
    if (next != color.visible) {
      color.visible = next;
      drawTemperatureTile(index);
    }
  }
}

void refreshUsageContent(const ProviderUsage& current, const ProviderUsage& rendered,
                         const char* providerName, bool claude) {
  if (!hasRenderedState || !windowEquals(current.fiveHour, rendered.fiveHour)) {
    drawWindowContent(FIVE_HOUR_CARD_Y, current.fiveHour, providerName);
  }
  if (!hasRenderedState || !windowEquals(current.weekly, rendered.weekly)) {
    drawWindowContent(WEEKLY_CARD_Y, current.weekly, providerName);
  }
  if (claude) {
    if (!hasRenderedState || current.modelLabel != rendered.modelLabel ||
        !windowEquals(current.modelWeekly, rendered.modelWeekly)) {
      drawModelWeeklyContent(current);
    }
  } else if (!hasRenderedState || current.creditsAvailable != rendered.creditsAvailable ||
             current.creditsUnlimited != rendered.creditsUnlimited ||
             current.creditsBalance != rendered.creditsBalance) {
    drawCreditsContent(current);
  }
  if (!hasRenderedState || current.plan != rendered.plan ||
      current.updated != rendered.updated) {
    drawFooterContent(current);
  }
}

void refreshSensorContent() {
  for (int index = 0; index < SENSOR_COUNT; ++index) {
    const auto& reading = state.sensorReadings[index];
    if (!hasRenderedState || reading != renderedState.sensorReadings[index]) {
      auto& color = tileColors[index];
      const uint16_t target = temperatureTileColor(reading);
      if (!hasRenderedState) {
        color.from = color.target = color.visible = target;
      } else if (target != color.target) {
        color.from = color.visible;
        color.target = target;
        color.startedAt = millis();
      }
      drawTemperatureTile(index);
    }
  }
  if (!hasRenderedState || state.psuOutput != renderedState.psuOutput) {
    drawSensorTile(SENSOR_COUNT, "PSU OUTPUT", M5.Display.color565(33, 62, 66), state.psuOutput);
  }
}

void refreshScreen() {
  if (!hasRenderedState) {
    drawStaticLayout();
  }
  if (!hasRenderedState || state.connected != renderedState.connected) {
    drawConnectionStatus(state.connected);
  }
  if (currentPage == PAGE_SENSORS) {
    refreshSensorContent();
  } else if (currentPage == PAGE_CLAUDE) {
    refreshUsageContent(state.claude, renderedState.claude, PROVIDER_NAMES[1], true);
  } else {
    refreshUsageContent(state.codex, renderedState.codex, PROVIDER_NAMES[0], false);
  }
  const ProviderUsage* provider = providerForPage(state);
  const ProviderUsage* renderedProvider = providerForPage(renderedState);
  if (!hasRenderedState ||
      (provider && (provider->valid != renderedProvider->valid ||
                    provider->error != renderedProvider->error))) {
    drawBottomLine(state);
  }

  renderedState = state;
  hasRenderedState = true;
}

void setDisplayAwake(bool awake) {
  if (awake) {
    if (!displayAsleep) return;
    M5.Display.wakeup();
    M5.Display.setBrightness(DISPLAY_BRIGHTNESS);
    displayAsleep = false;
    // The display controller may have lost its active frame while asleep.
    // Redraw once after waking; normal updates remain partial redraws.
    hasRenderedState = false;
    refreshScreen();
    return;
  }

  if (displayAsleep) return;
  M5.Display.sleep();
  M5.Display.waitDisplay();
  displayAsleep = true;
}

void parseWindow(JsonVariantConst src, WindowInfo& dst) {
  dst.available = src["available"] | false;
  dst.remainingPercent = src["remainingPercent"] | 0;
  dst.resetText = String((const char*)(src["resetText"] | "--"));
  dst.resetInText = String((const char*)(src["resetInText"] | "--"));
}

String formatPowerReading(JsonVariantConst value) {
  const float power = value | NAN;
  char powerText[8] = "--";
  if (std::isfinite(power) && power >= 0 && power < 10000) {
    snprintf(powerText, sizeof(powerText), "%.1f", power);
  }
  return String(powerText) + " W";
}

void updateSensorReading(JsonVariantConst sensor, SensorReading& reading) {
  reading.power = formatPowerReading(sensor["powerW"]);
  const float temperature = sensor["temperatureC"] | NAN;
  if (!std::isfinite(temperature) || temperature <= -100 || temperature >= 200) {
    reading.temperature = MISSING_TEMPERATURE;
    return;
  }
  const bool memory = strcmp(sensor["temperatureKind"] | "", "memory") == 0;
  if (reading.memoryTemperature != memory) {
    reading.memoryTemperature = memory;
    reading.minimum = reading.maximum = MISSING_TEMPERATURE;
  }
  reading.temperature = static_cast<int>(std::lround(temperature * 10));
  if (reading.minimum == MISSING_TEMPERATURE) {
    reading.minimum = reading.maximum = reading.temperature;
  } else {
    reading.minimum = min(reading.minimum, reading.temperature);
    reading.maximum = max(reading.maximum, reading.temperature);
  }
}

void setProviderErrors(const char* message) {
  for (ProviderUsage* provider : {&state.codex, &state.claude}) {
    provider->valid = false;
    provider->error = message;
  }
}

void handleUsageMessage(JsonDocument& doc, ProviderUsage& usage, bool claude) {
  state.connected = true;
  state.lastRxMs = millis();
  setDisplayAwake(true);
  usage.valid = doc["ok"] | false;
  usage.updated = String((const char*)(doc["updated"] | "--"));

  if (!usage.valid) {
    usage.error = String((const char*)(doc["error"] | (claude ? "Claude read failed" : "Codex read failed")));
    refreshScreen();
    return;
  }

  usage.error = "";
  parseWindow(doc["fiveHour"], usage.fiveHour);
  parseWindow(doc["weekly"], usage.weekly);
  usage.plan = String((const char*)(doc["plan"] | "--"));
  if (claude) {
    usage.modelLabel = String((const char*)(doc["modelLabel"] | "MODEL WEEK"));
    parseWindow(doc["modelWeekly"], usage.modelWeekly);
  } else {
    JsonVariantConst credits = doc["credits"];
    usage.creditsAvailable = credits["available"] | false;
    usage.creditsUnlimited = credits["unlimited"] | false;
    usage.creditsBalance = String((const char*)(credits["balance"] | "--"));
  }
  refreshScreen();
}

void handleJsonLine(const String& line) {
  JsonDocument doc;
  DeserializationError err = deserializeJson(doc, line);
  if (err) {
    setProviderErrors("Bad JSON from PC");
    refreshScreen();
    return;
  }

  String messageType = String((const char*)(doc["type"] | ""));
  if (messageType == "codex_heartbeat") {
    state.connected = true;
    state.codex.error = "";
    state.claude.error = "";
    state.lastRxMs = millis();
    setDisplayAwake(true);
    // Heartbeats can be the first message after a USB reconnect.  Redraw
    // here so the stale OFFLINE indicator is cleared immediately even when
    // no usage payload has arrived yet.
    refreshScreen();
    return;
  }
  if (messageType == "pc_sensors") {
    state.connected = true;
    state.lastRxMs = millis();
    for (int index = 0; index < SENSOR_COUNT; ++index) {
      updateSensorReading(doc[SENSOR_KEYS[index]], state.sensorReadings[index]);
    }
    state.psuOutput = formatPowerReading(doc["psuOutputW"]);
    setDisplayAwake(true);
    refreshScreen();
    return;
  }
  if (messageType == "codex_usage") {
    handleUsageMessage(doc, state.codex, false);
  } else if (messageType == "claude_usage") {
    handleUsageMessage(doc, state.claude, true);
  }
}
}  // namespace

void setup() {
  auto cfg = M5.config();
  M5.begin(cfg);
  // The Core2 starts in landscape. M5GFX 0.3 changed the numeric rotation
  // for that orientation, so keep the board's default.
  M5.Display.wakeup();
  M5.Display.setBrightness(DISPLAY_BRIGHTNESS);
  M5.Display.setTextWrap(false);
  tileCanvas.setColorDepth(16);
  tileCanvas.setTextWrap(false);
  tileCanvas.createSprite(TILE_W, TILE_H);

  Serial.begin(SERIAL_BAUD);
  rxLine.reserve(768);
  refreshScreen();
  if (SLEEP_DISPLAY_ON_DISCONNECT) {
    setDisplayAwake(false);
  }
}

void loop() {
  M5.update();
  if (!displayAsleep && (M5.BtnA.wasPressed() || M5.BtnC.wasPressed())) {
    const int step = M5.BtnA.wasPressed() ? PAGE_COUNT - 1 : 1;
    currentPage = static_cast<Page>((currentPage + step) % PAGE_COUNT);
    hasRenderedState = false;
    refreshScreen();
  }
  recoverSerialIfStale();

  while (Serial.available() > 0) {
    char ch = static_cast<char>(Serial.read());
    if (ch == '\n') {
      rxLine.trim();
      if (rxLine.length() > 0) handleJsonLine(rxLine);
      rxLine = "";
    } else if (ch != '\r') {
      if (rxLine.length() < 2048) rxLine += ch;
      else rxLine = "";
    }
  }

  if (state.connected && millis() - state.lastRxMs > PC_DISCONNECT_AFTER_MS) {
    state.connected = false;
    setProviderErrors("PC disconnected");
    for (auto& reading : state.sensorReadings) {
      reading.temperature = MISSING_TEMPERATURE;
      reading.power = "-- W";
    }
    state.psuOutput = "-- W";
      if (POWER_OFF_ON_DISCONNECT) {
        refreshScreen();
        delay(700);
        setProviderErrors("Power off...");
        refreshScreen();
        delay(500);
        M5.Power.powerOff();
      } else if (SLEEP_DISPLAY_ON_DISCONNECT) {
        setDisplayAwake(false);
      } else {
        // Keep the last layout visible so reconnect does not depend on
        // display-controller sleep/wakeup behavior.
        refreshScreen();
      }
  }

  if (currentPage == PAGE_SENSORS && !displayAsleep) animateTemperatureTiles();
  delay(5);
}
