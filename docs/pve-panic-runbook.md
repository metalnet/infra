# pve panicked — what to run

Use this when pve (192.168.10.3) reboots itself: the VMs die together, opnsense included, so the whole LAN
drops for a couple of minutes and everything comes back on its own.

The bot that would normally help lives in a container on mndev, **which is a guest of pve** — so it is dead
for exactly as long as the thing you are investigating. These commands need no bot.

## 1. The backtrace (from any machine with kubectl)

```bash
kubectl -n monitoring logs -l app=netconsole-receiver --tail=200 --prefix
```

Two receivers, on kube1 and kube2 — VMs on **talos1** and **talos2**, different physical hosts, so a pve
panic does not take them with it. If the panic made it onto the wire, the last lines here are the oops.

Same text, on the nodes themselves (survives a pod restart, not an OS upgrade):

```bash
talosctl -n 192.168.10.51 read /var/log/netconsole/pve.log
talosctl -n 192.168.10.52 read /var/log/netconsole/pve.log
```

## 2. The NVRAM copy (on pve, after it is back)

pve boots EFI and `efi_pstore` is already registered, so the kernel writes the oops to an EFI variable during
the panic. `systemd-pstore` archives it at the next boot:

```bash
ls -la /var/lib/systemd/pstore/
journalctl -u systemd-pstore --no-pager
```

This path survives a dead network, which is the one case netconsole cannot cover. It is small (~64 KB of EFI
variable store), so expect a truncated record — usually the oops header and the first frames, which is the
part that names the fault.

## 3. What happened just before (on pve)

```bash
journalctl -k -b -1 --no-pager | tail -200     # previous boot's kernel log
journalctl -b -1 --no-pager | tail -300        # previous boot, everything
cat /var/log/pve/tasks/index                    # no reboot/shutdown/stopall entry = it was not asked to
```

## 4. Was it a panic, or a reboot someone asked for?

Three signals, in order of strength:

1. **`journalctl -k -b -1` ends in an oops/panic** → it was a panic.
2. **The PVE task log has no `reboot`, `shutdown`, `stopall` or `qmstop`** before the boot → nobody asked.
3. **`node_boot_time_seconds` moved** (VictoriaMetrics) and the gap is ~30 s → consistent with
   `kernel.panic=30`: the box reset itself after the panic timeout rather than being power-cycled.

## 5. What to send on

Paste the netconsole tail and the pstore directory listing. Those two answer "what failed" and "what was it
doing", and neither needs the bot to be alive.
