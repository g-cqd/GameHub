using Mono.Cecil;
using Mono.Cecil.Cil;
using Mono.Cecil.Rocks;

/// <summary>
/// Surgical Mono.Cecil IL patcher for GTBikeV.dll on macOS/Wine/CrossOver:
///   1. Replaces GTBikeV.Activity.ScreenShot and GTBikeV.Utils.ScreenShot so they capture the
///      active macOS display natively via Ble.Win10.BridgeClient.CaptureMacScreenshot (which calls
///      BLE Bridge.app's ScreenCaptureKit SCScreenshotManager), with full try/catch(Exception)
///      so screenshot errors never abort GTBikeVScript or block Strava uploads / 5 km auto-shots.
///   2. Changes GTBikeV.Log.WriteLine to always flush the log writer so GTBikeV.log is never left
///      empty if the game exits or crashes.
///   3. Fixes GTBikeV.GTBikeVScript.DeinitializeMod so the Script.Yield() dismount loop cannot
///      deadlock on script abort.
/// </summary>
internal static class Program
{
    private static int Main(string[] args)
    {
        if (args.Length < 2)
        {
            Console.Error.WriteLine("Usage: PatchGTBikeV <input-GTBikeV.dll> <output-GTBikeV.dll> [scripts-dir]");
            return 2;
        }

        string inputPath = Path.GetFullPath(args[0]);
        string outputPath = Path.GetFullPath(args[1]);
        string scriptsDir = args.Length >= 3 ? Path.GetFullPath(args[2]) : Path.GetDirectoryName(inputPath)!;

        var resolver = new DefaultAssemblyResolver();
        resolver.AddSearchDirectory(scriptsDir);
        string? gameDir = Directory.GetParent(scriptsDir)?.FullName;
        if (gameDir != null)
            resolver.AddSearchDirectory(gameDir);

        var readerParams = new ReaderParameters
        {
            AssemblyResolver = resolver,
            ReadWrite = false,
            InMemory = true,
        };

        using var assembly = AssemblyDefinition.ReadAssembly(inputPath, readerParams);
        var module = assembly.MainModule;

        string bleDllPath = Path.Combine(scriptsDir, "BLE_Receiver.dll");
        using var bleAssembly = AssemblyDefinition.ReadAssembly(bleDllPath, readerParams);
        var bridgeClientType = bleAssembly.MainModule.GetType("Ble.Win10.BridgeClient")
            ?? throw new InvalidOperationException("Ble.Win10.BridgeClient not found in BLE_Receiver.dll (run tools/gtbikev-mac/build.py --install first)");
        var captureMacMethodDef = bridgeClientType.Methods.First(
            m => m.Name == "CaptureMacScreenshot" && m.Parameters.Count == 2);
        var captureMacScreenshot = module.ImportReference(captureMacMethodDef);

        var logType = module.GetType("GTBikeV.Log")
            ?? throw new InvalidOperationException("GTBikeV.Log not found");
        var logWarning = logType.Methods.First(m => m.Name == "Warning" && m.Parameters.Count == 1);

        // CRITICAL: Never use module.ImportReference(typeof(...)) when running on .NET 10 against
        // a .NET Framework 4.8 assembly — that would inject a [System.Private.CoreLib] reference
        // which fails to load on Wine/.NET Framework 4.8. Always bind to the target assembly's
        // own [mscorlib] AssemblyNameReference!
        var mscorlibRef = module.AssemblyReferences.First(r => r.Name == "mscorlib");
        var exceptionType = new TypeReference("System", "Exception", module, mscorlibRef, false);
        var getMessage = new MethodReference("get_Message", module.TypeSystem.String, exceptionType)
        {
            HasThis = true,
        };
        var stringTypeRef = new TypeReference("System", "String", module, mscorlibRef, false);
        var stringConcat = new MethodReference("Concat", module.TypeSystem.String, stringTypeRef)
        {
            HasThis = false,
            Parameters =
            {
                new ParameterDefinition(module.TypeSystem.String),
                new ParameterDefinition(module.TypeSystem.String),
            },
        };

        // 1. Patch Activity.ScreenShot to call Ble.Win10.BridgeClient.CaptureMacScreenshot + post ticker, wrapped in try/catch
        var activityType = module.GetType("GTBikeV.Activity")
            ?? throw new InvalidOperationException("GTBikeV.Activity not found");
        var activityScreenShot = activityType.Methods.First(m => m.Name == "ScreenShot" && m.Parameters.Count == 3);
        PatchActivityScreenShot(activityScreenShot, module, captureMacScreenshot, exceptionType, getMessage, stringConcat, logWarning);

        // 2. Patch Utils.ScreenShot to call Ble.Win10.BridgeClient.CaptureMacScreenshot, wrapped in try/catch
        var utilsType = module.GetType("GTBikeV.Utils")
            ?? throw new InvalidOperationException("GTBikeV.Utils not found");
        var utilsScreenShot = utilsType.Methods.First(m => m.Name == "ScreenShot" && m.Parameters.Count == 3);
        PatchUtilsScreenShot(utilsScreenShot, module, captureMacScreenshot, exceptionType, getMessage, stringConcat, logWarning);

        // 3. Flush GTBikeV.Log.WriteLine unconditionally so logs are never lost on crash/exit
        var logWriteLine = logType.Methods.First(m => m.Name == "WriteLine" && m.Parameters.Count == 2);
        PatchLogAlwaysFlush(logWriteLine);

        // 4. Remove blocking Script.Yield() loop in GTBikeVScript.DeinitializeMod
        var scriptType = module.GetType("GTBikeV.GTBikeVScript")
            ?? throw new InvalidOperationException("GTBikeV.GTBikeVScript not found");
        var deinitMethod = scriptType.Methods.First(m => m.Name == "DeinitializeMod" && m.Parameters.Count == 0);
        PatchDeinitializeModYield(deinitMethod);

        // 5. Redirect GTBikeV.Network.StravaAPI endpoints from the inactive official gtbikev.com
        //    Strava OAuth proxy to our local BLE Bridge Strava proxy (http://127.0.0.1:47112),
        //    which authenticates via the user's personal Strava API app (e.g. "olo GTA V").
        var stravaType = module.GetType("GTBikeV.Network.StravaAPI");
        if (stravaType != null)
            PatchStravaEndpoints(stravaType);

        string? outDir = Path.GetDirectoryName(outputPath);
        if (!string.IsNullOrEmpty(outDir))
            Directory.CreateDirectory(outDir);

        assembly.Write(outputPath);
        Console.WriteLine($"Successfully patched {outputPath}");
        return 0;
    }

    private static void PatchActivityScreenShot(
        MethodDefinition method,
        ModuleDefinition module,
        MethodReference captureMacScreenshot,
        TypeReference exceptionType,
        MethodReference getMessage,
        MethodReference stringConcat,
        MethodDefinition logWarning)
    {
        // Reuse existing references directly from the original method body so assembly versions match .NET 4.8 exactly.
        var origInstrs = method.Body.Instructions;
        var userActivitiesPathField = origInstrs
            .Select(i => i.Operand as FieldReference)
            .First(f => f != null && f.Name == "UserActivitiesPath")!;
        var getStartDateLocal = origInstrs
            .Select(i => i.Operand as MethodReference)
            .First(m => m != null && m.Name == "get_StartDateLocal")!;
        var dateTimeToString = origInstrs
            .Select(i => i.Operand as MethodReference)
            .First(m => m != null && m.DeclaringType.Name == "DateTime" && m.Name == "ToString")!;
        var getTotalMovingTime = origInstrs
            .Select(i => i.Operand as MethodReference)
            .First(m => m != null && m.Name == "get_TotalMovingTime")!;
        var stringFormatArr = origInstrs
            .Select(i => i.Operand as MethodReference)
            .First(m => m != null && m.DeclaringType.Name == "String" && m.Name == "Format")!;
        var getScreenshotSaved = origInstrs
            .Select(i => i.Operand as MethodReference)
            .First(m => m != null && m.Name == "get_ScreenshotSaved")!;
        var utilsFormat = origInstrs
            .Select(i => i.Operand as MethodReference)
            .First(m => m != null && m.DeclaringType.Name == "Utils" && m.Name == "Format")!;
        var postTicker = origInstrs
            .Select(i => i.Operand as MethodReference)
            .First(m => m != null && m.Name == "PostTicker")!;

        var dateTimeType = getStartDateLocal.ReturnType;
        var objectType = module.TypeSystem.Object;
        var int32Type = module.TypeSystem.Int32;
        var stringType = module.TypeSystem.String;

        var body = method.Body;
        body.Instructions.Clear();
        body.ExceptionHandlers.Clear();
        body.Variables.Clear();
        body.InitLocals = true;

        var dtVar = new VariableDefinition(dateTimeType);
        var pathVar = new VariableDefinition(stringType);
        var errVar = new VariableDefinition(stringType);
        var exVar = new VariableDefinition(exceptionType);
        body.Variables.Add(dtVar);
        body.Variables.Add(pathVar);
        body.Variables.Add(errVar);
        body.Variables.Add(exVar);

        var il = body.GetILProcessor();

        // try {
        //   string path = string.Format("{0}GTBikeV_{1}_{2:D2}{3}{4:D4}.jpg", new object[5] {
        //       Config.UserActivitiesPath, StartDateLocal.ToString("yyyyMMdd_HHmmss"),
        //       sequence, type, (int)(TotalMovingTime / 1000.0) });
        //   if (BridgeClient.CaptureMacScreenshot(path, out string err)) {
        //       Notification.PostTicker(Utils.Format(Strings.ScreenshotSaved), false, true);
        //   } else {
        //       Log.Warning("Activity.ScreenShot failed: " + err);
        //   }
        // } catch (Exception ex) {
        //   Log.Warning("Activity.ScreenShot skipped: " + ex.Message);
        // }
        var tryStart = il.Create(OpCodes.Ldstr, "{0}GTBikeV_{1}_{2:D2}{3}{4:D4}.jpg");
        var finalRet = il.Create(OpCodes.Ret);
        var failBranch = il.Create(OpCodes.Ldstr, "Activity.ScreenShot failed: ");

        il.Append(tryStart);
        il.Append(il.Create(OpCodes.Ldc_I4_5));
        il.Append(il.Create(OpCodes.Newarr, objectType));

        // [0] = Config.UserActivitiesPath
        il.Append(il.Create(OpCodes.Dup));
        il.Append(il.Create(OpCodes.Ldc_I4_0));
        il.Append(il.Create(OpCodes.Ldsfld, userActivitiesPathField));
        il.Append(il.Create(OpCodes.Stelem_Ref));

        // [1] = this.StartDateLocal.ToString("yyyyMMdd_HHmmss")
        il.Append(il.Create(OpCodes.Dup));
        il.Append(il.Create(OpCodes.Ldc_I4_1));
        il.Append(il.Create(OpCodes.Ldarg_0));
        il.Append(il.Create(OpCodes.Call, getStartDateLocal));
        il.Append(il.Create(OpCodes.Stloc, dtVar));
        il.Append(il.Create(OpCodes.Ldloca, dtVar));
        il.Append(il.Create(OpCodes.Ldstr, "yyyyMMdd_HHmmss"));
        il.Append(il.Create(OpCodes.Call, dateTimeToString));
        il.Append(il.Create(OpCodes.Stelem_Ref));

        // [2] = sequence (arg2)
        il.Append(il.Create(OpCodes.Dup));
        il.Append(il.Create(OpCodes.Ldc_I4_2));
        il.Append(il.Create(OpCodes.Ldarg_2));
        il.Append(il.Create(OpCodes.Box, int32Type));
        il.Append(il.Create(OpCodes.Stelem_Ref));

        // [3] = type (arg3)
        il.Append(il.Create(OpCodes.Dup));
        il.Append(il.Create(OpCodes.Ldc_I4_3));
        il.Append(il.Create(OpCodes.Ldarg_3));
        il.Append(il.Create(OpCodes.Stelem_Ref));

        // [4] = (int)(this.TotalMovingTime / 1000L)
        il.Append(il.Create(OpCodes.Dup));
        il.Append(il.Create(OpCodes.Ldc_I4_4));
        il.Append(il.Create(OpCodes.Ldarg_0));
        il.Append(il.Create(OpCodes.Call, getTotalMovingTime));
        il.Append(il.Create(OpCodes.Ldc_I4, 1000));
        il.Append(il.Create(OpCodes.Conv_I8));
        il.Append(il.Create(OpCodes.Div));
        il.Append(il.Create(OpCodes.Conv_I4));
        il.Append(il.Create(OpCodes.Box, int32Type));
        il.Append(il.Create(OpCodes.Stelem_Ref));

        il.Append(il.Create(OpCodes.Call, stringFormatArr));
        il.Append(il.Create(OpCodes.Stloc, pathVar));

        // BridgeClient.CaptureMacScreenshot(path, out err)
        il.Append(il.Create(OpCodes.Ldloc, pathVar));
        il.Append(il.Create(OpCodes.Ldloca, errVar));
        il.Append(il.Create(OpCodes.Call, captureMacScreenshot));
        il.Append(il.Create(OpCodes.Brfalse, failBranch));

        // Notification.PostTicker(Utils.Format(Strings.ScreenshotSaved), false, true)
        il.Append(il.Create(OpCodes.Call, getScreenshotSaved));
        il.Append(il.Create(OpCodes.Call, utilsFormat));
        il.Append(il.Create(OpCodes.Ldc_I4_0));
        il.Append(il.Create(OpCodes.Ldc_I4_1));
        il.Append(il.Create(OpCodes.Call, postTicker));
        il.Append(il.Create(OpCodes.Pop));
        il.Append(il.Create(OpCodes.Leave, finalRet));

        // else: Log.Warning("Activity.ScreenShot failed: " + err)
        il.Append(failBranch);
        il.Append(il.Create(OpCodes.Ldloc, errVar));
        il.Append(il.Create(OpCodes.Call, stringConcat));
        il.Append(il.Create(OpCodes.Call, logWarning));
        il.Append(il.Create(OpCodes.Leave, finalRet));

        // catch (Exception ex): Log.Warning("Activity.ScreenShot skipped: " + ex.Message)
        var catchStart = il.Create(OpCodes.Stloc, exVar);
        il.Append(catchStart);
        il.Append(il.Create(OpCodes.Ldstr, "Activity.ScreenShot skipped: "));
        il.Append(il.Create(OpCodes.Ldloc, exVar));
        il.Append(il.Create(OpCodes.Callvirt, getMessage));
        il.Append(il.Create(OpCodes.Call, stringConcat));
        il.Append(il.Create(OpCodes.Call, logWarning));
        il.Append(il.Create(OpCodes.Leave, finalRet));
        il.Append(finalRet);

        body.ExceptionHandlers.Add(new ExceptionHandler(ExceptionHandlerType.Catch)
        {
            CatchType = exceptionType,
            TryStart = tryStart,
            TryEnd = catchStart,
            HandlerStart = catchStart,
            HandlerEnd = finalRet,
        });

        body.OptimizeMacros();
        Console.WriteLine($"  Patched {method.FullName}: native macOS ScreenCaptureKit bridge + try/catch");
    }

    private static void PatchUtilsScreenShot(
        MethodDefinition method,
        ModuleDefinition module,
        MethodReference captureMacScreenshot,
        TypeReference exceptionType,
        MethodReference getMessage,
        MethodReference stringConcat,
        MethodDefinition logWarning)
    {
        // public static void ScreenShot(DateTime date, int XOffset, int sequence)
        var origInstrs = method.Body.Instructions;
        var userActivitiesPathField = origInstrs
            .Select(i => i.Operand as FieldReference)
            .First(f => f != null && f.Name == "UserActivitiesPath")!;
        var dateTimeToString = origInstrs
            .Select(i => i.Operand as MethodReference)
            .First(m => m != null && m.DeclaringType.Name == "DateTime" && m.Name == "ToString")!;
        var stringFormat3 = origInstrs
            .Select(i => i.Operand as MethodReference)
            .First(m => m != null && m.DeclaringType.Name == "String" && m.Name == "Format")!;

        var int32Type = module.TypeSystem.Int32;
        var stringType = module.TypeSystem.String;

        var body = method.Body;
        body.Instructions.Clear();
        body.ExceptionHandlers.Clear();
        body.Variables.Clear();
        body.InitLocals = true;

        var pathVar = new VariableDefinition(stringType);
        var errVar = new VariableDefinition(stringType);
        var exVar = new VariableDefinition(exceptionType);
        body.Variables.Add(pathVar);
        body.Variables.Add(errVar);
        body.Variables.Add(exVar);

        var il = body.GetILProcessor();

        var tryStart = il.Create(OpCodes.Ldstr, "{0}GTBikeV_{1}_{2:D2}.jpg");
        var finalRet = il.Create(OpCodes.Ret);
        var failBranch = il.Create(OpCodes.Ldstr, "Utils.ScreenShot failed: ");

        il.Append(tryStart);
        il.Append(il.Create(OpCodes.Ldsfld, userActivitiesPathField));
        il.Append(il.Create(OpCodes.Ldarga, method.Parameters[0]));
        il.Append(il.Create(OpCodes.Ldstr, "yyyyMMdd_HHmmss"));
        il.Append(il.Create(OpCodes.Call, dateTimeToString));
        il.Append(il.Create(OpCodes.Ldarg_2));
        il.Append(il.Create(OpCodes.Box, int32Type));
        il.Append(il.Create(OpCodes.Call, stringFormat3));
        il.Append(il.Create(OpCodes.Stloc, pathVar));

        il.Append(il.Create(OpCodes.Ldloc, pathVar));
        il.Append(il.Create(OpCodes.Ldloca, errVar));
        il.Append(il.Create(OpCodes.Call, captureMacScreenshot));
        il.Append(il.Create(OpCodes.Brfalse, failBranch));
        il.Append(il.Create(OpCodes.Leave, finalRet));

        il.Append(failBranch);
        il.Append(il.Create(OpCodes.Ldloc, errVar));
        il.Append(il.Create(OpCodes.Call, stringConcat));
        il.Append(il.Create(OpCodes.Call, logWarning));
        il.Append(il.Create(OpCodes.Leave, finalRet));

        var catchStart = il.Create(OpCodes.Stloc, exVar);
        il.Append(catchStart);
        il.Append(il.Create(OpCodes.Ldstr, "Utils.ScreenShot skipped: "));
        il.Append(il.Create(OpCodes.Ldloc, exVar));
        il.Append(il.Create(OpCodes.Callvirt, getMessage));
        il.Append(il.Create(OpCodes.Call, stringConcat));
        il.Append(il.Create(OpCodes.Call, logWarning));
        il.Append(il.Create(OpCodes.Leave, finalRet));
        il.Append(finalRet);

        body.ExceptionHandlers.Add(new ExceptionHandler(ExceptionHandlerType.Catch)
        {
            CatchType = exceptionType,
            TryStart = tryStart,
            TryEnd = catchStart,
            HandlerStart = catchStart,
            HandlerEnd = finalRet,
        });

        body.OptimizeMacros();
        Console.WriteLine($"  Patched {method.FullName}: native macOS ScreenCaptureKit bridge + try/catch");
    }

    private static void PatchLogAlwaysFlush(MethodDefinition method)
    {
        var body = method.Body;
        body.SimplifyMacros();
        var instrs = body.Instructions;
        int patched = 0;

        for (int i = 0; i + 4 < instrs.Count; i++)
        {
            if (instrs[i].OpCode == OpCodes.Ldsfld
                && instrs[i].Operand is FieldReference fr && fr.Name == "LogLevel"
                && instrs[i + 1].OpCode == OpCodes.Ldc_I4 && instrs[i + 1].Operand is int level && level == 3
                && (instrs[i + 2].OpCode == OpCodes.Ble || instrs[i + 2].OpCode == OpCodes.Ble_S)
                && instrs[i + 4].OpCode == OpCodes.Callvirt
                && instrs[i + 4].Operand is MethodReference mr && mr.Name == "Flush")
            {
                instrs[i].OpCode = OpCodes.Nop;
                instrs[i].Operand = null;
                instrs[i + 1].OpCode = OpCodes.Nop;
                instrs[i + 1].Operand = null;
                instrs[i + 2].OpCode = OpCodes.Nop;
                instrs[i + 2].Operand = null;
                patched++;
            }
        }

        body.OptimizeMacros();
        if (patched == 0)
            Console.WriteLine($"  {method.FullName}: flush guard not found (already patched?)");
        else
            Console.WriteLine($"  Patched {method.FullName}: always flush log writer ({patched} site)");
    }

    private static void PatchDeinitializeModYield(MethodDefinition method)
    {
        var body = method.Body;
        body.SimplifyMacros();
        var instrs = body.Instructions;
        int patched = 0;

        for (int i = 0; i < instrs.Count; i++)
        {
            if (instrs[i].OpCode == OpCodes.Call
                && instrs[i].Operand is MethodReference mr
                && mr.DeclaringType.FullName == "GTA.Script"
                && mr.Name == "Yield")
            {
                var yieldInstr = instrs[i];
                yieldInstr.OpCode = OpCodes.Nop;
                yieldInstr.Operand = null;

                for (int j = i + 1; j < Math.Min(i + 10, instrs.Count); j++)
                {
                    if ((instrs[j].OpCode == OpCodes.Brfalse || instrs[j].OpCode == OpCodes.Brfalse_S)
                        && ReferenceEquals(instrs[j].Operand, yieldInstr))
                    {
                        instrs[j].OpCode = OpCodes.Pop;
                        instrs[j].Operand = null;
                        patched++;
                        break;
                    }
                }
            }
        }

        body.OptimizeMacros();
        if (patched == 0)
            Console.WriteLine($"  {method.FullName}: Yield loop not found (already patched?)");
        else
            Console.WriteLine($"  Patched {method.FullName}: removed blocking Script.Yield() loop ({patched} site)");
    }

    private static void PatchStravaEndpoints(TypeDefinition stravaType)
    {
        const string localConnected = "http://127.0.0.1:47112/connected?gtbikevkey=local";
        const string localConnect = "http://127.0.0.1:47112/connect?gtbikevkey=local";

        int patched = 0;
        var allTypes = new List<TypeDefinition> { stravaType };
        allTypes.AddRange(stravaType.NestedTypes);

        foreach (var t in allTypes)
        {
            foreach (var m in t.Methods)
            {
                if (!m.HasBody) continue;
                foreach (var ins in m.Body.Instructions)
                {
                    if (ins.OpCode == OpCodes.Ldstr && ins.Operand is string s)
                    {
                        if (s.Contains("gtbikevstravalink/v1/connected", StringComparison.OrdinalIgnoreCase))
                        {
                            ins.Operand = localConnected;
                            patched++;
                        }
                        else if (s.Contains("gtbikevstravalink/v1/connect", StringComparison.OrdinalIgnoreCase))
                        {
                            ins.Operand = localConnect;
                            patched++;
                        }
                    }
                }
            }
        }

        if (patched == 0)
            Console.WriteLine("  GTBikeV.Network.StravaAPI: endpoints not found (already patched?)");
        else
            Console.WriteLine($"  Patched GTBikeV.Network.StravaAPI: redirected {patched} endpoint(s) to http://127.0.0.1:47112");
    }
}
