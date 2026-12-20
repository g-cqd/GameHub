// Client side of tools/gtbikev-mac/ble-bridge.swift: the Mac's Bluetooth LE over a line protocol on 127.0.0.1:47110.
// Replaces the WinRT Bluetooth calls of GTBikeV's BLE_Receiver.dll (Wine has no Windows.Devices.Bluetooth).
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using BLEReceiver;

namespace Ble.Win10;

internal sealed class BridgeAdvertisement
{
	public ulong Address;
	public int Rssi;
	public string Name;
	public List<Guid> ServiceUuids = new List<Guid>();
	public Dictionary<ushort, byte[]> MfgData = new Dictionary<ushort, byte[]>();
}

public static class BridgeClient
{
	private static readonly object _lock = new object();
	private static TcpClient _tcp;
	private static NetworkStream _stream;
	private static Thread _reader;
	private static Thread _dispatcher;
	private static readonly BlockingCollection<Action> _events = new BlockingCollection<Action>();
	private static readonly ConcurrentDictionary<int, TaskCompletionSource<string>> _pending = new ConcurrentDictionary<int, TaskCompletionSource<string>>();
	private static int _nextId;
	private static bool _wantScan;
	private static DateTime _lastConnectAttempt = DateTime.MinValue;
	private static bool _warned;

	public static readonly ConcurrentDictionary<ulong, string> Names = new ConcurrentDictionary<ulong, string>();

	/// <summary>Advertisements (raised on the event thread).</summary>
	internal static event Action<BridgeAdvertisement> Advertisement;

	/// <summary>Connection changes: address, connected (raised on the event thread).</summary>
	public static event Action<ulong, bool> ConnectionChanged;

	private static readonly ConcurrentDictionary<string, Action<byte[]>> _valueHandlers = new ConcurrentDictionary<string, Action<byte[]>>();

	public static int Port
	{
		get
		{
			string text = Environment.GetEnvironmentVariable("BLE_BRIDGE_PORT");
			return int.TryParse(text, out var result) ? result : 47110;
		}
	}

	public static bool IsConnected
	{
		get
		{
			lock (_lock)
			{
				return _tcp != null && _tcp.Connected;
			}
		}
	}

	public static string Addr(ulong address) => address.ToString("x12");

	public static string Uuid(Guid g) => g.ToString("D").ToLowerInvariant();

	public static string Key(ulong address, Guid service, Guid characteristic) => Addr(address) + " " + Uuid(service) + " " + Uuid(characteristic);

	/// <summary>Connects to the bridge when not connected (at most every 2 s); true when connected.</summary>
	public static bool EnsureConnected()
	{
		lock (_lock)
		{
			if (_tcp != null && _tcp.Connected)
			{
				return true;
			}
			if ((DateTime.UtcNow - _lastConnectAttempt).TotalSeconds < 2.0)
			{
				return false;
			}
			_lastConnectAttempt = DateTime.UtcNow;
			try
			{
				TcpClient tcpClient = new TcpClient();
				tcpClient.NoDelay = true;
				tcpClient.Connect("127.0.0.1", Port);
				_tcp = tcpClient;
				_stream = tcpClient.GetStream();
				_warned = false;
				if (_dispatcher == null)
				{
					_dispatcher = new Thread(DispatchLoop) { IsBackground = true, Name = "BLE bridge events" };
					_dispatcher.Start();
				}
				_reader = new Thread(ReadLoop) { IsBackground = true, Name = "BLE bridge reader" };
				_reader.Start(tcpClient);
				Log.Information("Connected to the Mac BLE bridge on 127.0.0.1:" + Port);
				if (_wantScan)
				{
					SendLine("SCAN 1");
				}
				return true;
			}
			catch (Exception ex)
			{
				_tcp = null;
				_stream = null;
				if (!_warned)
				{
					_warned = true;
					Log.Error("Cannot reach the Mac BLE bridge on 127.0.0.1:" + Port + " (" + ex.Message + "). Start it with `launcher/hub ble-bridge`.");
				}
				return false;
			}
		}
	}

	private static void SendLine(string line)
	{
		byte[] bytes = Encoding.UTF8.GetBytes(line + "\n");
		lock (_lock)
		{
			if (_stream == null)
			{
				throw new IOException("BLE bridge not connected");
			}
			_stream.Write(bytes, 0, bytes.Length);
		}
	}

	public static void Scan(bool on)
	{
		_wantScan = on;
		if (EnsureConnected())
		{
			try
			{
				SendLine(on ? "SCAN 1" : "SCAN 0");
			}
			catch (Exception ex)
			{
				Log.Warning("BLE bridge: scan request failed: " + ex.Message);
			}
		}
	}

	public static void Send(string line)
	{
		if (EnsureConnected())
		{
			try
			{
				SendLine(line);
			}
			catch (Exception ex)
			{
				Log.Warning("BLE bridge: send failed: " + ex.Message);
			}
		}
	}

	/// <summary>Sends "&lt;command&gt; &lt;id&gt; &lt;args&gt;" and returns the reply after "R &lt;id&gt; " ("OK ..." or "ERR ..."), or "ERR timeout".</summary>
	public static async Task<string> Request(string command, string args, int timeoutMs)
	{
		if (!EnsureConnected())
		{
			return "ERR no-bridge";
		}
		int num = Interlocked.Increment(ref _nextId);
		TaskCompletionSource<string> tcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
		_pending[num] = tcs;
		try
		{
			SendLine(command + " " + num + " " + args);
		}
		catch (Exception ex)
		{
			_pending.TryRemove(num, out _);
			return "ERR " + ex.Message;
		}
		Task task = await Task.WhenAny(tcs.Task, Task.Delay(timeoutMs));
		_pending.TryRemove(num, out _);
		return (task == tcs.Task) ? tcs.Task.Result : "ERR timeout";
	}

	public static void AddValueHandler(string key, Action<byte[]> handler)
	{
		_valueHandlers.AddOrUpdate(key, handler, (string k, Action<byte[]> h) => (Action<byte[]>)Delegate.Combine(h, handler));
	}

	public static void RemoveValueHandler(string key, Action<byte[]> handler)
	{
		lock (_valueHandlers)
		{
			if (_valueHandlers.TryGetValue(key, out var value))
			{
				Action<byte[]> action = (Action<byte[]>)Delegate.Remove(value, handler);
				if (action == null)
				{
					_valueHandlers.TryRemove(key, out _);
				}
				else
				{
					_valueHandlers[key] = action;
				}
			}
		}
	}

	private static void DispatchLoop()
	{
		foreach (Action item in _events.GetConsumingEnumerable())
		{
			try
			{
				item();
			}
			catch (Exception ex)
			{
				Log.Error("BLE bridge event handler failed: " + ex);
			}
		}
	}

	private static void ReadLoop(object state)
	{
		TcpClient tcpClient = (TcpClient)state;
		try
		{
			using StreamReader streamReader = new StreamReader(tcpClient.GetStream(), new UTF8Encoding(false));
			string line;
			while ((line = streamReader.ReadLine()) != null)
			{
				Handle(line);
			}
		}
		catch (Exception ex)
		{
			Log.Warning("BLE bridge connection lost: " + ex.Message);
		}
		lock (_lock)
		{
			if (_tcp == tcpClient)
			{
				_tcp = null;
				_stream = null;
			}
		}
		try
		{
			tcpClient.Close();
		}
		catch
		{
		}
		foreach (KeyValuePair<int, TaskCompletionSource<string>> item in _pending)
		{
			item.Value.TrySetResult("ERR bridge-closed");
		}
		Log.Warning("Disconnected from the Mac BLE bridge");
	}

	private static void Handle(string line)
	{
		string[] t = line.Split(' ');
		switch (t[0])
		{
		case "R":
		{
			if (t.Length >= 3 && int.TryParse(t[1], out var result) && _pending.TryRemove(result, out var value))
			{
				value.TrySetResult(line.Substring(t[0].Length + t[1].Length + 2));
			}
			break;
		}
		case "ADV":
		{
			if (t.Length < 6)
			{
				break;
			}
			BridgeAdvertisement ad = new BridgeAdvertisement
			{
				Address = ulong.Parse(t[1], NumberStyles.HexNumber),
				Rssi = int.TryParse(t[2], out var rssi) ? rssi : 0,
				Name = (t[3] == "-") ? "" : Encoding.UTF8.GetString(FromHex(t[3]))
			};
			if (t[4] != "-")
			{
				foreach (string s in t[4].Split(','))
				{
					if (Guid.TryParse(s, out var g))
					{
						ad.ServiceUuids.Add(g);
					}
				}
			}
			if (t[5] != "-")
			{
				foreach (string m in t[5].Split(','))
				{
					int eq = m.IndexOf('=');
					if (eq > 0 && ushort.TryParse(m.Substring(0, eq), out var cid))
					{
						ad.MfgData[cid] = FromHex(m.Substring(eq + 1));
					}
				}
			}
			if (ad.Name.Length > 0)
			{
				Names[ad.Address] = ad.Name;
			}
			_events.Add(delegate
			{
				Advertisement?.Invoke(ad);
			});
			break;
		}
		case "CONN":
		{
			if (t.Length >= 3)
			{
				ulong address = ulong.Parse(t[1], NumberStyles.HexNumber);
				bool connected = t[2] == "1";
				_events.Add(delegate
				{
					ConnectionChanged?.Invoke(address, connected);
				});
			}
			break;
		}
		case "VAL":
		{
			if (t.Length >= 5 && _valueHandlers.TryGetValue(t[1] + " " + t[2] + " " + t[3], out var handler))
			{
				byte[] data = FromHex(t[4]);
				_events.Add(delegate
				{
					handler(data);
				});
			}
			break;
		}
		case "STATE":
			Log.Information("Mac Bluetooth state: " + ((t.Length > 1) ? t[1] : "?"));
			break;
		case "HELLO":
			Log.Information("BLE bridge: " + line);
			break;
		}
	}

	public static byte[] FromHex(string hex)
	{
		byte[] array = new byte[hex.Length / 2];
		for (int i = 0; i < array.Length; i++)
		{
			array[i] = Convert.ToByte(hex.Substring(i * 2, 2), 16);
		}
		return array;
	}

	public static string ToHex(byte[] data)
	{
		StringBuilder stringBuilder = new StringBuilder(data.Length * 2);
		foreach (byte b in data)
		{
			stringBuilder.Append(b.ToString("x2"));
		}
		return (stringBuilder.Length == 0) ? "" : stringBuilder.ToString();
	}

	/// <summary>
	/// Captures the macOS main display as a JPEG via the native BLE Bridge (ScreenCaptureKit),
	/// avoiding Wine GDI+ Graphics.CopyFromScreen failures on Metal fullscreen displays.
	/// </summary>
	public static bool CaptureMacScreenshot(string outputPath, out string error)
	{
		error = "";
		try
		{
			if (string.IsNullOrEmpty(outputPath))
			{
				error = "empty-path";
				return false;
			}
			string hexPath = ToHex(Encoding.UTF8.GetBytes(outputPath));
			string reply = Request("SCREENSHOT", hexPath, 8000).GetAwaiter().GetResult();
			if (reply != null && reply.StartsWith("OK", StringComparison.Ordinal))
			{
				return true;
			}
			error = reply ?? "no-reply";
			return false;
		}
		catch (Exception ex)
		{
			error = ex.Message;
			return false;
		}
	}
}
