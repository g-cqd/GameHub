import importlib.machinery, types, subprocess, sys
from pathlib import Path
HUB_PATH = Path(__file__).resolve().parents[2] / "launcher/hub"
l = importlib.machinery.SourceFileLoader("hub", str(HUB_PATH)); m = types.ModuleType("hub")
m.__file__ = str(HUB_PATH); l.exec_module(m)
o = types.SimpleNamespace(debug=None, dxgi=None, metalfx=None, upscaler=None)
rt = m.PROVIDER_RUNTIME["steam"]
env = m.session_env(rt, "steam", o)
bg = sys.argv[1] == "bg"
cmd = [str(m.RUNTIMES / rt / "bin/wine")] + sys.argv[2:]
if bg:
    subprocess.Popen(cmd, env=env, cwd=str(m.TEMP), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
else:
    r = subprocess.run(cmd, env=env, cwd=str(m.TEMP), capture_output=True, text=True, timeout=90)
    print("\n".join(x for x in (r.stdout + r.stderr).splitlines() if not x.startswith(("compatdb", "info:", "warn:"))))
