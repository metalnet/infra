# netconsole receiver

pve panicked and rebooted itself on 2026-12-11 15:11 and again on 2026-12-14 16:00:56 — the second time
it was only noticed because `node_boot_time_seconds` moved and the PVE task log showed no shutdown. The
kernel messages that would name the fault went to a receiver on **mndev**, which is a guest on pve: a host
panic freezes QEMU, so the listener stopped reading at the moment the backtrace arrived. Nothing was
captured.

This DaemonSet listens on **UDP 6666** on **kube1 and kube2**, which run on talos1 and talos2 — different
physical hosts from pve. Two targets, so one node being down or upgraded does not cost the capture.

## Reading what it caught

```bash
kubectl -n monitoring logs -l app=netconsole-receiver --tail=100
# the same text on the node, surviving pod restarts:
talosctl -n 192.168.10.51 read /var/log/netconsole/pve.log
```

Talos keeps `/var` on the ephemeral partition: the file survives reboots and is wiped on an upgrade.
That is accepted for a backtrace from the next panic; mirror it if it needs to outlive an upgrade.

## The sender: pve

`netconsole` sends to a **literal MAC**, because ARP is exactly what fails on a wedged host. Get the
MACs on pve:

```bash
ping -c1 192.168.10.51; ping -c1 192.168.10.52
ip neigh show 192.168.10.51
ip neigh show 192.168.10.52
```

Then, with those two MACs and the uplink device that carries 192.168.10.3 (`vmbr0.10` here):

```bash
# /etc/modprobe.d/netconsole.conf
options netconsole netconsole=@192.168.10.3/vmbr0.10,6666@192.168.10.51/<kube1-mac>,6666@192.168.10.52/<kube2-mac>

# /etc/modules-load.d/netconsole.conf
netconsole

# /etc/systemd/system/netconsole-late.service
[Unit]
Description=Reload netconsole once the VLAN device exists
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'modprobe -r netconsole || true; modprobe netconsole'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
```

The late unit exists because `systemd-modules-load` runs **before** `vmbr0.10` is created, so the module
can load with no device and never bind.

Keep the sysctls from 2026-12-11 as well — `kernel.printk = 7 4 1 7` is what makes netconsole print
anything at all (it is a console, and quieter messages never reach it), and `panic=30`,
`panic_on_oops=1`, `hardlockup_panic=1` turn a hang into a reboot that sends the backtrace:

```bash
# /etc/sysctl.d/99-panic.conf
kernel.printk = 7 4 1 7
kernel.panic = 30
kernel.panic_on_oops = 1
kernel.hardlockup_panic = 1
kernel.softlockup_panic = 1
```

## Test it, do not assume it

```bash
# on pve
echo "netconsole test $(date -u)" > /dev/kmsg
dmesg | grep -i netconsole      # "network logging started" and the target list

# on a machine with kubectl
kubectl -n monitoring logs -l app=netconsole-receiver --tail=5
```

If the test message does not arrive, the order to check is: the console loglevel (`/proc/sys/kernel/printk`
must start with 7), the target MACs, and whether the module bound to the VLAN device rather than the
bridge.
