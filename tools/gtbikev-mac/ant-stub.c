/* ANT_Receiver.dll stand-in for GTBikeV under Wine on macOS: there is no ANT+ USB stick passthrough, and GTBikeV's
 * native ANT receiver crashed GTA V (an access violation in ucrtbase's C++ exception handling) seconds after the mod
 * started. This stub reports "no ANT receiver" (Start fails), so GTBikeV goes on to Bluetooth (BLE_Receiver.dll over
 * ble-bridge). The getters return GTBikeV's "no data" values (-1, 255): GTBikeV prefers ANT readings over Bluetooth ones
 * unless they are those, so zeros here would hide the trainer's watts. Same exports as the original; built and installed by build.py (the original is kept as .orig). */
#include <stdint.h>

#define EXPORT __declspec(dllexport)

typedef struct {
    uint16_t DeviceId, ManufacturerId, SerialNum, ModelNum;
    uint8_t SwVersion, DeviceType, Score, Present;
} DeviceInfo;

EXPORT void Initialize(const char *logPath) { (void)logPath; }
EXPORT int AddDevice(uint8_t type, uint16_t id) { (void)type; (void)id; return 0; }
EXPORT int FilterDevice(uint8_t function, uint16_t type) { (void)function; (void)type; return 0; }
EXPORT int Start(void) { return 0; }
EXPORT void Close(void) {}
EXPORT int GetStatus(void) { return 0; }
EXPORT int Update(void) { return 0; }
EXPORT uint8_t GetDevices(void) { return 0; }
EXPORT DeviceInfo GetDeviceInfo(uint8_t index) { (void)index; DeviceInfo d = {0}; return d; }
EXPORT DeviceInfo GetDeviceInfoByFunction(uint8_t function) { (void)function; DeviceInfo d = {0}; return d; }
EXPORT float GetSpeed(void) { return -1.0f; }
EXPORT int WasLastSpeedVirtual(void) { return 0; }
EXPORT int GetPower(void) { return -1; }
EXPORT uint8_t GetCadence(void) { return 255; }
EXPORT uint8_t GetHeartRate(void) { return 255; }
EXPORT uint8_t GetSport(void) { return 0; }
EXPORT int64_t CTRL_GetUniChar(void) { return 0; }
EXPORT int CTRL_GetGenericCommand(void) { return 0; }
EXPORT int16_t GetSteeringAngle(void) { return 32767; }
EXPORT int SetTerrainResistance(float slope, float friction) { (void)slope; (void)friction; return 0; }
EXPORT int SetWindResistance(float k, int speed, float drafting) { (void)k; (void)speed; (void)drafting; return 0; }
EXPORT int SetWeight(float weight, float bike) { (void)weight; (void)bike; return 0; }
EXPORT int SetTerrainFeel(uint8_t road, uint8_t intensity) { (void)road; (void)intensity; return 0; }
EXPORT int SetBasicResistance(uint8_t r) { (void)r; return 0; }
EXPORT int SetTargetPower(uint16_t p) { (void)p; return 0; }
EXPORT int SetWheelCircumference(uint16_t c) { (void)c; return 0; }
EXPORT int SetWheelDiameter(uint16_t d) { (void)d; return 0; }
EXPORT int SetPowerCurveParams(float a, float b, float c, float d, uint16_t limit) { (void)a; (void)b; (void)c; (void)d; (void)limit; return 0; }
