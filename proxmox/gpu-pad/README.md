# Macro pad daemon

Listens to a SayoDevice O3C (keys F13 to F15, knob F16 and F17) on the Proxmox host, shows the choices on its screen and runs one of the allowed programs after a second press.

| File | Goes to |
|---|---|
| `gpu_pad_daemon.py`, `gpu_pad/` | `/opt/gpu-pad/` |
| `config.json` | `/etc/gpu-pad/config.json` |
| `gpu-pad.service` | `/etc/systemd/system/` |
| not included | `/etc/gpu-pad/env` with `NTFY_URL=<your ntfy topic>`, readable by root only |

Only programs in `allowed_programs` can run. Tests, without a pad: `python3 -m unittest -v test_gpu_pad_daemon` in this folder.
