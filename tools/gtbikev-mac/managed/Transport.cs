// The Ble.Win10 layer of GTBikeV's BLE_Receiver.dll, rewritten over BridgeClient (the Mac's CoreBluetooth) instead of
// WinRT. Same type and member names as the original layer, so the rest of the decompiled assembly compiles unchanged
// except for the few spots tools/gtbikev-mac/build.py patches. The small Gatt* types stand in for the WinRT ones
// that leaked into the service layer.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using BLEReceiver;
using Ble.Common;
using Ble.Interface;

namespace Ble.Win10;

[Flags]
public enum GattCharacteristicProperties : uint
{
	None = 0u,
	Broadcast = 1u,
	Read = 2u,
	WriteWithoutResponse = 4u,
	Write = 8u,
	Notify = 0x10u,
	Indicate = 0x20u,
	AuthenticatedSignedWrites = 0x40u,
	ExtendedProperties = 0x80u
}

public enum GattCommunicationStatus
{
	Success,
	Unreachable,
	ProtocolError,
	AccessDenied
}

public sealed class GattSession : IDisposable
{
	public void Dispose()
	{
	}
}

public sealed class GattDeviceService : IDisposable
{
	public Guid Uuid { get; }

	public ulong Address { get; }

	public GattSession Session { get; } = new GattSession();

	public GattDeviceService(ulong address, Guid uuid)
	{
		Address = address;
		Uuid = uuid;
	}

	public void Dispose()
	{
	}
}

public sealed class GattDeviceServicesResult
{
	public GattCommunicationStatus Status;

	public IReadOnlyList<GattDeviceService> Services = new List<GattDeviceService>();
}

public class BasicDeviceInfo : Ble.Common.BasicDeviceInfo
{
	public string WindowsId { get; set; }

	public BasicDeviceInfo(string name, ulong address, string id)
		: base(name, address)
	{
		WindowsId = id;
	}
}

public class Adaptor : Ble.Common.Adaptor
{
	public override async Task<IEnumerable<Ble.Common.BasicDeviceInfo>> EnumerateDevices(int timeout_ms, bool pairing_state, CancellationToken cancel, Action<Ble.Common.BasicDeviceInfo, CancellationTokenSource> onDeviceFound)
	{
		List<Ble.Common.BasicDeviceInfo> found = new List<Ble.Common.BasicDeviceInfo>();
		CancellationTokenSource cts = CancellationTokenSource.CreateLinkedTokenSource(cancel);
		Action<BridgeAdvertisement> handler = delegate(BridgeAdvertisement ad)
		{
			if (found.Any((Ble.Common.BasicDeviceInfo d) => d.Address == ad.Address))
			{
				return;
			}
			BasicDeviceInfo basicDeviceInfo = new BasicDeviceInfo(ad.Name, ad.Address, BridgeClient.Addr(ad.Address));
			found.Add(basicDeviceInfo);
			onDeviceFound?.Invoke(basicDeviceInfo, cts);
		};
		BridgeClient.Advertisement += handler;
		BridgeClient.Scan(on: true);
		try
		{
			await Task.Delay(timeout_ms, cts.Token);
		}
		catch (TaskCanceledException)
		{
		}
		BridgeClient.Advertisement -= handler;
		return found;
	}

	public override Task<Ble.Common.BasicDeviceInfo> GetDevice(ulong address)
	{
		BridgeClient.Names.TryGetValue(address, out var value);
		return Task.FromResult((Ble.Common.BasicDeviceInfo)new BasicDeviceInfo(value ?? "BLE device", address, BridgeClient.Addr(address)));
	}
}

public class AdListener : IDisposable
{
	public DeviceFilter DeviceFilter;

	public Dictionary<ulong, AdvertisedInfo> ReceivedInfo = new Dictionary<ulong, AdvertisedInfo>();

	protected Dictionary<ulong, List<Action<ulong>>> _waiters = new Dictionary<ulong, List<Action<ulong>>>();

	private bool _started;

	public void Start()
	{
		if (!_started)
		{
			_started = true;
			BridgeClient.Advertisement += Received;
		}
		BridgeClient.Scan(on: true);
	}

	public async Task<AdvertisedInfo> WaitForAd(ulong bluetoothAddr, int timeoutMs, CancellationToken cancel)
	{
		TaskCompletionSource<AdvertisedInfo> tcs = new TaskCompletionSource<AdvertisedInfo>();
		cancel.Register(delegate
		{
			tcs.TrySetCanceled();
		});
		CancellationTokenSource cts = new CancellationTokenSource(timeoutMs);
		cts.Token.Register(delegate
		{
			tcs.TrySetCanceled();
		});
		lock (_waiters)
		{
			if (!_waiters.ContainsKey(bluetoothAddr) || _waiters[bluetoothAddr] == null)
			{
				_waiters[bluetoothAddr] = new List<Action<ulong>>();
			}
			_waiters[bluetoothAddr].Add(delegate(ulong addr)
			{
				tcs.TrySetResult(ReceivedInfo[addr]);
			});
		}
		AdvertisedInfo result = await tcs.Task;
		cts.Dispose();
		return result;
	}

	public async Task<AdvertisedInfo[]> Enumerate(int timeoutMs, CancellationToken cancel, Action<AdvertisedInfo> onFound)
	{
		Start();
		if (!BridgeClient.IsConnected)
		{
			Log.Warning("Bluetooth (the Mac BLE bridge) is not available yet");
		}
		lock (_waiters)
		{
			_waiters[0uL] = new List<Action<ulong>>
			{
				delegate(ulong addr)
				{
					AdvertisedInfo advertisedInfo = ReceivedInfo[addr];
					if (advertisedInfo.ServiceUUIDs.Count > 0)
					{
						onFound?.Invoke(advertisedInfo);
					}
				}
			};
		}
		try
		{
			await Task.Delay(timeoutMs, cancel);
		}
		catch (TaskCanceledException)
		{
		}
		lock (_waiters)
		{
			return ReceivedInfo.Values.ToArray();
		}
	}

	private void Received(BridgeAdvertisement ad)
	{
		if (ad.ServiceUuids.Count == 0 || (DeviceFilter != null && ((DeviceFilter.ByAddress.Any() && (!DeviceFilter.ByAddress.TryGetValue(ad.Address, out var value) || !value)) || (DeviceFilter.ByName != null && !ad.Name.Contains(DeviceFilter.ByName)) || (DeviceFilter.ByServiceUUID.Any() && !DeviceFilter.ByServiceUUID.Any((Guid d) => ad.ServiceUuids.Contains(d))))))
		{
			return;
		}
		AdvertisedInfo advertisedInfo = new AdvertisedInfo
		{
			Address = ad.Address,
			Name = ad.Name,
			ServiceUUIDs = ad.ServiceUuids,
			MfgData = ad.MfgData,
			DataSections = new Dictionary<byte, byte[]>()
		};
		List<Action<ulong>> list = new List<Action<ulong>>();
		lock (_waiters)
		{
			bool flag = !ReceivedInfo.ContainsKey(ad.Address);
			ReceivedInfo[ad.Address] = advertisedInfo;
			if (_waiters.ContainsKey(ad.Address) && _waiters[ad.Address] != null)
			{
				list.AddRange(_waiters[ad.Address]);
			}
			if (flag && _waiters.ContainsKey(0uL) && _waiters[0uL] != null)
			{
				Log.Verbose($"NEW Adv from {advertisedInfo.FormattedAddress} {advertisedInfo.Name} {advertisedInfo.ServiceUUIDs.First()}");
				list.AddRange(_waiters[0uL]);
			}
			_waiters[ad.Address] = null;
		}
		foreach (Action<ulong> item in list)
		{
			item(ad.Address);
		}
	}

	public void RemoveWaiters(ulong address)
	{
		lock (_waiters)
		{
			_waiters.Remove(address);
			ReceivedInfo.Remove(address);
		}
	}

	public void Dispose()
	{
		lock (_waiters)
		{
			_waiters.Clear();
		}
		BridgeClient.Advertisement -= Received;
		_started = false;
		BridgeClient.Scan(on: false);
	}
}

public class DeviceConnection : Ble.Common.DeviceConnection
{
	public BasicDeviceInfo BasicDeviceInfo;

	private bool _connected;

	private ulong _address;

	public override bool IsConnected => _connected;

	public override byte[] GapAddr => BitConverter.GetBytes(_address).Take(6).ToArray();

	public ulong BluetoothAddress => _address;

	public virtual async Task<bool> Connect(Ble.Common.BasicDeviceInfo deviceInfo)
	{
		BasicDeviceInfo = (deviceInfo as BasicDeviceInfo) ?? throw new TypeAccessException("Expected Ble.Win10.DeviceInfo");
		_address = deviceInfo.Address;
		BridgeClient.ConnectionChanged -= OnConnectionChanged;
		BridgeClient.ConnectionChanged += OnConnectionChanged;
		string text = await BridgeClient.Request("CONNECT", BridgeClient.Addr(_address), 30000);
		if (!text.StartsWith("OK"))
		{
			Log.Error("BLE bridge could not connect to " + deviceInfo.Name + " " + BasicDeviceInfo.AddressString + ": " + text);
			BridgeClient.ConnectionChanged -= OnConnectionChanged;
			return false;
		}
		_connected = true;
		return true;
	}

	public virtual async Task Disconnect()
	{
		if (_address == 0)
		{
			Log.Warning("Trying to disconnect a DeviceConnection with a NULL BluetoothLEDevice");
			return;
		}
		BridgeClient.ConnectionChanged -= OnConnectionChanged;
		BridgeClient.Send("DISCONNECT " + BridgeClient.Addr(_address));
		if (_connected)
		{
			_connected = false;
			FireOnDisconnected(BasicDeviceInfo);
		}
		await Task.CompletedTask;
	}

	private void OnConnectionChanged(ulong address, bool connected)
	{
		if (address != _address)
		{
			return;
		}
		if (connected && !_connected)
		{
			_connected = true;
			FireOnConnected(BasicDeviceInfo);
		}
		else if (!connected && _connected)
		{
			_connected = false;
			FireOnDisconnected(BasicDeviceInfo);
		}
	}

	public async Task<GattDeviceServicesResult> GetGattServicesAsync()
	{
		string text = await BridgeClient.Request("SERVICES", BridgeClient.Addr(_address), 10000);
		GattDeviceServicesResult gattDeviceServicesResult = new GattDeviceServicesResult();
		if (!text.StartsWith("OK"))
		{
			Log.Warning("Failed to get services: " + text);
			gattDeviceServicesResult.Status = GattCommunicationStatus.Unreachable;
			return gattDeviceServicesResult;
		}
		List<GattDeviceService> list = new List<GattDeviceService>();
		foreach (string item in text.Split(' ').Skip(1))
		{
			if (Guid.TryParse(item, out var result))
			{
				list.Add(new GattDeviceService(_address, result));
			}
		}
		gattDeviceServicesResult.Services = list;
		return gattDeviceServicesResult;
	}

	public async Task<Characteristic> GetCharacteristic(string serviceUuid, string characteristicUuid)
	{
		Guid wanted = Guid.Parse(characteristicUuid);
		return (await GetCharacteristics(Guid.Parse(serviceUuid)))?.FirstOrDefault((Characteristic c) => c.GetUUID() == wanted);
	}

	public async Task<List<Characteristic>> GetCharacteristics(Guid serviceUuid)
	{
		try
		{
			string text = await BridgeClient.Request("CHARS", BridgeClient.Addr(_address) + " " + BridgeClient.Uuid(serviceUuid), 10000);
			if (!text.StartsWith("OK"))
			{
				Log.Error($"Could not get characteristics for service {serviceUuid}, {text}");
				return null;
			}
			List<Characteristic> list = new List<Characteristic>();
			foreach (string item in text.Split(' ').Skip(1))
			{
				int num = item.LastIndexOf(':');
				if (num > 0 && Guid.TryParse(item.Substring(0, num), out var result) && uint.TryParse(item.Substring(num + 1), NumberStyles.Integer, CultureInfo.InvariantCulture, out var result2))
				{
					list.Add(new Characteristic(_address, serviceUuid, result, (GattCharacteristicProperties)result2));
				}
			}
			if (list.Count == 0)
			{
				Log.Error($"Could not get characteristics for service {serviceUuid}, none reported");
				return null;
			}
			return list;
		}
		catch (Exception ex)
		{
			Log.Error($"Error getting characteristics for service {serviceUuid} {ex.Message}");
			return null;
		}
	}

	public override Task<bool> Pair()
	{
		return Task.FromResult(result: true);
	}
}

public class Characteristic : IGotData, IWriteData
{
	private readonly ulong _address;

	private readonly Guid _service;

	private readonly Guid _uuid;

	private readonly GattCharacteristicProperties _properties;

	private bool _notifying;

	private bool _indicating;

	public int Mtu => 20;

	public event GotDataDelegate OnGotData;

	public Characteristic(ulong address, Guid service, Guid uuid, GattCharacteristicProperties properties)
	{
		_address = address;
		_service = service;
		_uuid = uuid;
		_properties = properties;
		BridgeClient.AddValueHandler(Key, GotData);
	}

	private string Key => BridgeClient.Key(_address, _service, _uuid);

	private string Args => BridgeClient.Addr(_address) + " " + BridgeClient.Uuid(_service) + " " + BridgeClient.Uuid(_uuid);

	protected void GotData(byte[] data)
	{
		OnGotData?.Invoke(data);
	}

	public void Dispose()
	{
		BridgeClient.RemoveValueHandler(Key, GotData);
	}

	private static string Hex(byte[] data)
	{
		return (data == null || data.Length == 0) ? "-" : BridgeClient.ToHex(data);
	}

	public async Task<bool> WriteNoResp(byte[] data)
	{
		if (!HasFlag(GattCharacteristicProperties.WriteWithoutResponse))
		{
			return false;
		}
		string text = await BridgeClient.Request("WRITE", Args + " 0 " + Hex(data), 5000);
		if (!text.StartsWith("OK"))
		{
			Log.Error($"Exception ocurred while writing without response to char {_uuid} data {BitConverter.ToString(data)}: {text}");
			return false;
		}
		return true;
	}

	public async Task<bool> WriteWithResp(byte[] data)
	{
		if (!HasFlag(GattCharacteristicProperties.Write))
		{
			return false;
		}
		string text = await BridgeClient.Request("WRITE", Args + " 1 " + Hex(data), 5000);
		if (!text.StartsWith("OK"))
		{
			Log.Error($"Exception ocurred while writing with response to char {_uuid} data {BitConverter.ToString(data)}: {text}");
			return false;
		}
		return true;
	}

	public async Task<byte[]> Read()
	{
		string text = await BridgeClient.Request("READ", Args, 5000);
		if (!text.StartsWith("OK"))
		{
			Log.Error("Exception ocurred while reading characteristic " + text);
			return null;
		}
		byte[] array = BridgeClient.FromHex(text.Length > 3 ? text.Substring(3).Trim() : "");
		Log.Verbose($"Read char {_uuid} data {BitConverter.ToString(array)}");
		return array;
	}

	public async Task<bool> EnableNotifyOrIndicate(bool notify, bool indicate)
	{
		bool flag = notify || indicate;
		string text = await BridgeClient.Request("NOTIFY", Args + (flag ? " 1" : " 0"), 10000);
		if (!text.StartsWith("OK"))
		{
			Log.Error($"Could not {(flag ? "enable" : "disable")} notifications on char {_uuid}: {text}");
			Log.Error($"The CharacteristicProperties for char {_uuid} are {_properties}");
			return false;
		}
		_notifying = notify;
		_indicating = indicate;
		Log.Verbose($"Write CCCD: notify={notify} indicate={indicate} for {_uuid}");
		return true;
	}

	public Guid GetUUID()
	{
		return _uuid;
	}

	public bool HasFlag(GattCharacteristicProperties flag)
	{
		return (_properties & flag) == flag;
	}

	public Task<bool> NotifyEnabled()
	{
		return Task.FromResult(_notifying);
	}

	public Task<bool> IndicateEnabled()
	{
		return Task.FromResult(_indicating);
	}
}

public static class PairedDevices
{
	public static Task ListPairedDevicesAsync()
	{
		Console.WriteLine("Paired device listing is not available through the Mac BLE bridge.");
		return Task.CompletedTask;
	}
}
