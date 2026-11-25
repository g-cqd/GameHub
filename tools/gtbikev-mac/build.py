#!/usr/bin/env python3
"""Rebuild GTBikeV's BLE_Receiver.dll so that it uses the Mac's Bluetooth through ble-bridge instead of WinRT.

  tools/gtbikev-mac/build.py [--game DIR] [--install]

Also replaces ANT_Receiver.dll with ant-stub.c (no ANT+ under Wine here; the native one crashed the game).

Steps: decompile the original BLE_Receiver.dll (ilspycmd) into $HUB_ROOT/work/gtbikev-ble, replace its Ble.Win10 layer
with managed/*.cs, patch the three files where WinRT types leaked out of that layer, build it for .NET Framework 4.8,
and with --install put it in the game's Scripts folder (the original is kept as Scripts/BLE_Receiver.dll.winrt, which is
also what later runs decompile, so the script can be run again after a GTBikeV update that leaves it in place).

Needs the .NET SDK and ilspycmd under $HUB_ROOT/toolchains/dotnet (see README.md). The decompiled GTBikeV code stays
on the volume; only our replacement layer and these patches are in the repository.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = Path(os.environ.get("HUB_ROOT", "/Volumes/ExT2/GameHub"))
DOTNET = ROOT / "toolchains/dotnet"
WORK = ROOT / "work/gtbikev-ble"
MINGW = next(iter(sorted((ROOT / "toolchains").glob("llvm-mingw-*/bin/x86_64-w64-mingw32-clang"))), None)
WIN10_REPLACED = ["Adaptor", "AdListener", "BasicDeviceInfo", "Characteristic", "DeviceConnection", "PairedDevices"]

CSPROJ = """<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <AssemblyName>BLE_Receiver</AssemblyName>
    <GenerateAssemblyInfo>False</GenerateAssemblyInfo>
    <TargetFramework>net48</TargetFramework>
    <LangVersion>latest</LangVersion>
    <AllowUnsafeBlocks>True</AllowUnsafeBlocks>
    <Nullable>disable</Nullable>
    <NoWarn>CS0162;CS0168;CS0169;CS0219;CS0414;CS0649;CS1998;CS4014;CS8632</NoWarn>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Microsoft.NETFramework.ReferenceAssemblies" Version="1.0.3" PrivateAssets="all" />
    <Reference Include="Google.Protobuf"><HintPath>{scripts}/Google.Protobuf.dll</HintPath><Private>false</Private></Reference>
    <!-- for Google.Protobuf's overloads; the compiled code binds to byte[] overloads as the original does -->
    <Reference Include="System.Memory"><HintPath>{scripts}/System.Memory.dll</HintPath><Private>false</Private></Reference>
    <Reference Include="System.Buffers"><HintPath>{scripts}/System.Buffers.dll</HintPath><Private>false</Private></Reference>
  </ItemGroup>
</Project>
"""

# BLEBaseDevice.Connect/Disconnect: ILSpy cannot decompile them (they await WinRT operations); these are rebuilt from
# the original IL, with the WinRT session handling (only a log line) left out.
CONNECT = """	public override async Task<bool> Connect(Ble.Common.BasicDeviceInfo deviceInfo)
	{
		bool allServicesConfigured = true;
		Disconnecting = false;
		if (!(await base.Connect(deviceInfo)))
		{
			Log.Error("Could not connect to " + deviceInfo.Name);
			return false;
		}
		GattDeviceServicesResult serviceResult = await GetGattServicesAsync();
		if (serviceResult.Status == GattCommunicationStatus.Success)
		{
			foreach (GattDeviceService service in serviceResult.Services)
			{
				if (!ServiceFactory.IsServiceSupported(service))
				{
					continue;
				}
				CommonSession = service.Session;
				BLEBaseService instance = ServiceFactory.CreateServiceInstance(service, this);
				if (instance != null)
				{
					AddService(service.Uuid, instance);
					bool before = allServicesConfigured;
					allServicesConfigured = before & await ServiceList[service.Uuid].ConfigureChars(this);
					if (!allServicesConfigured)
					{
						Log.Error(string.Format("Service {0} in {1} could not be configured properly.", service.Uuid, deviceInfo.Name));
					}
				}
			}
			if (ServiceList.Count == 0)
			{
				Log.Error(string.Format("Device {0} reports {1} available services but none are retrieved.", deviceInfo.Name, serviceResult.Services.Count));
			}
		}
		else
		{
			Log.Error(string.Format("Device {0} returns {1} when getting service list", deviceInfo.Name, serviceResult.Status));
		}
		return ServiceList.Count > 0 & allServicesConfigured;
	}
"""

DISCONNECT = """	public override async Task Disconnect()
	{
		if (Disconnecting)
		{
			return;
		}
		Disconnecting = true;
		foreach (BLEBaseService value in ServiceList.Values)
		{
			value.Dispose();
		}
		ServiceList.Clear();
		CommonSession?.Dispose();
		CommonSession = null;
		await base.Disconnect();
	}
"""


def run(cmd, ok_codes=(0,), **kw):
    env = dict(os.environ, DOTNET_ROOT=str(DOTNET), DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_NOLOGO="1",
               PATH=f"{DOTNET}:{os.environ.get('PATH', '')}")
    r = subprocess.run([str(c) for c in cmd], env=env, capture_output=True, text=True, **kw)
    if r.returncode not in ok_codes:
        sys.exit(f"failed: {' '.join(map(str, cmd))}\n{r.stdout[-4000:]}\n{r.stderr[-2000:]}")
    return r.stdout


def patch_base_device(text):
    # drop the two compiler-generated state machines ILSpy left behind
    text = re.sub(r"\t\[StructLayout\(LayoutKind\.Auto\)\]\n\t\[CompilerGenerated\]\n\tprivate struct _003C(Connect|Disconnect)_003Ed__\d+ : IAsyncStateMachine\n\t\{.*?\n\t\}\n\n",
                  "", text, flags=re.S)
    text, n1 = re.subn(r"\t\[AsyncStateMachine\(typeof\(_003CConnect_003Ed__\d+\)\)\]\n\tpublic override Task<bool> Connect\(Ble\.Common\.BasicDeviceInfo deviceInfo\)\n\t\{.*?\n\t\}\n",
                       CONNECT, text, flags=re.S)
    text, n2 = re.subn(r"\t\[AsyncStateMachine\(typeof\(_003CDisconnect_003Ed__\d+\)\)\]\n\tpublic override Task Disconnect\(\)\n\t\{.*?\n\t\}\n",
                       DISCONNECT, text, flags=re.S)
    text, n3 = re.subn(r"\n\tpublic static void SessionStatusChanged\(GattSession session, GattSessionStatusChangedEventArgs args\)\n\t\{.*?\n\t\}\n",
                       "\n", text, flags=re.S)
    if (n1, n2, n3) != (1, 1, 1) or "IAsyncStateMachine" in text:
        sys.exit(f"BLEBaseDevice.cs did not match the expected decompilation (Connect {n1}, Disconnect {n2}, Session {n3}); "
                 "GTBikeV's BLE_Receiver changed, update tools/gtbikev-mac/build.py")
    return text


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--game", default=str(ROOT / "Library/Epic/GTAV"), help="GTA V folder (with Scripts/)")
    ap.add_argument("--install", action="store_true", help="install the result into Scripts/")
    args = ap.parse_args()
    scripts = Path(args.game) / "Scripts"
    original = scripts / "BLE_Receiver.dll.winrt"
    live = scripts / "BLE_Receiver.dll"
    source = original if original.exists() else live
    if not source.exists():
        sys.exit(f"no BLE_Receiver.dll in {scripts}")
    ilspy = DOTNET / "tools/ilspycmd"
    if not ilspy.exists():
        sys.exit(f"ilspycmd not found at {ilspy} (see tools/gtbikev-mac/README.md)")

    src = WORK / "src"
    shutil.rmtree(WORK, ignore_errors=True)
    src.mkdir(parents=True)
    print(f"decompiling {source}")
    # ILSpy reports the methods it cannot decompile (all in the WinRT layer replaced below) with a non-zero exit
    run([ilspy, "-p", "-o", src, "-r", scripts, source], ok_codes=(0, 70))
    for name in WIN10_REPLACED:
        (src / "Ble.Win10" / f"{name}.cs").unlink()
    for f in (HERE / "managed").glob("*.cs"):
        shutil.copy2(f, src / "Ble.Win10" / f.name)
    for f in src.rglob("*.cs"):
        t = f.read_text(encoding="utf-8-sig")
        t2 = re.sub(r"^using Windows\.[\w.]+;\n", "", t, flags=re.M)
        if f.name == "BLEBaseDevice.cs":
            t2 = patch_base_device(t2)
        if t2 != t:
            f.write_text(t2, encoding="utf-8")
    for p in src.glob("*.csproj"):
        p.unlink()
    (src / "BLE_Receiver.csproj").write_text(CSPROJ.replace("{scripts}", str(scripts)))
    print("building")
    out = WORK / "out"
    run([DOTNET / "dotnet", "build", "-c", "Release", "-o", out, src / "BLE_Receiver.csproj"])
    built = out / "BLE_Receiver.dll"
    print(f"built {built}")
    ant = WORK / "ANT_Receiver.dll"
    if not MINGW:
        sys.exit("llvm-mingw not found under toolchains/ (toolchains/provision.sh)")
    run([MINGW, "-O2", "-shared", "-static", "-o", ant, HERE / "ant-stub.c"])
    print(f"built {ant}")
    if args.install:
        ant_live, ant_orig = scripts / "ANT_Receiver.dll", scripts / "ANT_Receiver.dll.orig"
        if ant_live.exists() and not ant_orig.exists():
            shutil.copy2(ant_live, ant_orig)
            print(f"kept the original as {ant_orig}")
        shutil.copy2(ant, ant_live)
        print(f"installed {ant_live}")
        if not original.exists():
            shutil.copy2(live, original)
            print(f"kept the original as {original}")
        shutil.copy2(built, live)
        print(f"installed {live}")

        # Patch GTBikeV.dll (native macOS ScreenCaptureKit screenshots, try/catch safety,
        # always-flush logging, non-deadlocking DeinitializeMod).
        patcher_proj = HERE / "patch-gtbikev" / "PatchGTBikeV.csproj"
        gtbikev_live = scripts / "GTBikeV.dll"
        gtbikev_orig = scripts / "GTBikeV.dll.orig"
        if patcher_proj.exists() and gtbikev_live.exists():
            if not gtbikev_orig.exists():
                shutil.copy2(gtbikev_live, gtbikev_orig)
                print(f"kept the original as {gtbikev_orig}")
            patcher_out = WORK / "patch-gtbikev-bin"
            run([DOTNET / "dotnet", "build", "-c", "Release", "-o", patcher_out, patcher_proj])
            patched_dll = WORK / "GTBikeV.patched.dll"
            run([DOTNET / "dotnet", patcher_out / "PatchGTBikeV.dll", gtbikev_orig, patched_dll, scripts])
            shutil.copy2(patched_dll, gtbikev_live)
            print(f"installed patched {gtbikev_live}")


if __name__ == "__main__":
    main()
