# Runbook: NIC missing after a reboot (PCIe link training failure)

Distinct from `pve-nic-hang.md`. There the NIC exists and stops passing traffic;
here the NIC is **not on the PCI bus at all**, so the host boots without it.

## Symptom

- A `bridge-ports` interface is simply absent — `ip -br link` never lists it
- `ifup` fails at boot with `error: vmbr1: bridge port enp2s0 does not exist`
- Any guest bridged onto that interface has a dead network on that leg, while the
  guest itself is `running` and the host is quorate — so `pve-upgrade-reboot.yml`
  and `qm list` both look healthy
- Repeated **warm** reboots do not fix it, and neither does a clean shutdown +
  power button on. **Only pulling the AC cord fixes it** (see Cause)

> **Status (2026-12-14): known, unfixed, accepted.** No software fix exists for
> this hardware. pve03 stays in the monthly n8n patch, and the WAN is restored
> by hand by pulling the power cord after each patch until the NIC is replaced
> (see [Permanent fix](#permanent-fix)).

The 2026-09-01 case: the monthly patch rebooted pve03 at 02:39 and pfSense lost
its WAN. Three warm reboots (02:40, 08:38, 09:16) all came up without the card.
Internet was down for the whole site until the card was physically reseated.

## Confirm it

```bash
journalctl -b 0 -k | grep -c r8169            # 0 = the driver never even saw a device
journalctl -b 0 -k | grep '0000:00:1c.0'      # the root port, and whether it retrained
lspci -nnk | grep -i ethernet
```

A link-training failure looks like this — note the root port **is** enumerated,
it is only the downstream link that is dead, leaving the bus behind it empty:

```
pci 0000:00:1c.0: [8086:a116] type 01 class 0x060400 PCIe Root Port
pci 0000:00:1c.0: PCI bridge to [bus 02]
pci 0000:00:1c.0: removing 2.5GT/s downstream link speed restriction
pci 0000:00:1c.0: retraining failed
```

Compare against a healthy boot, which has no retrain lines and populates the bus:

```
pci 0000:02:00.0: [10ec:8125] type 00 class 0x020000 PCIe Endpoint
r8169 0000:02:00.0 eth0: RTL8125B, XID 641, IRQ 136
r8169 0000:02:00.0 enp2s0: renamed from eth0
```

A second, worse variant: the BIOS hides the root port itself, so no
`00:1c.0` lines appear at all and `/sys/bus/pci/devices/0000:00:1c.0` does not
exist. The firmware's own POST found no card, which shows the fault exists
before Linux starts (seen 2026-10-01 and 2026-12-14).

## Cause

The M.2 slot on this board is fed from **standby (always-on) power**. As long as
the AC cord is plugged in, the RTL8125B never loses power: not on a warm reboot,
not on a full chipset reset, not on shutdown (S5). After a reset the card can be
left in a state where it never answers PCIe link training, and the only thing
that clears it is removing AC power.

The failure is intermittent but frequent: **8 of 9** warm reboots between
2026-10-01 and 2026-12-01 lost the card. Evidence from
`journalctl --list-boots` on pve03:

| Previous boot ended with | Card present on next boot |
|---|---|
| warm reboot (Oct 1 ×3, Oct 5 ×3, Oct 13, Dec 1) | **no**, 8 times |
| warm reboot (Nov 1) | yes, once (unexplained) |
| full chipset reset, `reboot=pci` (Dec 14) | **no** |
| shutdown + power button, cord still plugged in (Dec 14) | **no** |
| shutdown + AC cord pulled (every case) | yes, every time |

Causes that are **ruled out** on pve03, so don't spend time on them:

- **Not the reset method.** The default ACPI reset writes `0x06` to port `0xCF9`
  (hard reset, rails stay up). Tested 2026-12-14 with `echo pci >
  /sys/kernel/reboot/type` (kernel cold mode → CF9 `0x0E`, a full reset that drops
  the main rails for a few seconds): the card was still missing. `reboot=pci`
  does not help.
- **Not fixable by power-off (S5).** Tested 2026-12-14: clean shutdown, then
  power button, cord left in. The card was still missing. That is what proves
  the slot is on standby power.
- **Not the kernel.** Failures span kernels 7.0.14-14, -20, -26 and -31.

- **Not ASPM.** The kernel logs `ACPI FADT declares the system doesn't support
  PCIe ASPM, so disable it`, so ASPM is already off globally. The r8169
  `can't disable ASPM; OS doesn't have ASPM control` line is cosmetic, and
  `pcie_aspm=off` on the cmdline would be a no-op.
- **Not Wake-on-LAN** holding the card in an aux-powered state. `ethtool enp2s0`
  reports `Wake-on: d` — already disabled.

## Recover

**Pull the AC cord.** Rebooting, power-off and the power button do not work, so
don't spend time on them:

```bash
# from the host, if you can still reach it (the LAN NIC eno1 is fine)
poweroff
# wait for it to go dark, unplug the power cord for ~10s, plug in, press power
```

Then confirm:

```bash
ip -br link show enp2s0           # UP
ip -br link show master vmbr1     # enp2s0 is listed
```

Physically reseating the M.2 card also works, and is what was done on
2026-09-01, but it is strictly more invasive than removing power.

Do not expect `pcie-nic-recovery.service` to help. It has failed on every real
event (see below).

## Mitigate

```bash
ansible-playbook playbooks/infra/pcie-nic-recovery.yml --limit pve03
ansible-playbook playbooks/infra/pcie-nic-recovery.yml          # whole pve group
```

Installs `pcie-nic-recovery.service`, which runs **before** `networking.service`
and, for any NIC recorded in `/etc/pcie-nic-recovery.conf` that is missing at
boot, resets its parent port's link state machine and rescans — escalating to
removing the port and re-enumerating from the root complex if a plain rescan is
not enough. If the card comes back after `ifup` has already run, it re-enslaves
it into the right bridge.

It is a no-op on a healthy boot: every action is gated on the interface already
being missing, so it never touches a working link. Only NICs behind a real PCIe
port are registered — a root-complex integrated NIC such as pve03's onboard
`eno1` has no parent port to reset and is filtered out at install time.

**It has never worked on a real failure.** It ran on every failed boot from
2026-10-01 to 2026-12-14 and exited `FAILURE` every time. When the BIOS has hidden
the root port there is nothing left to reset (`/sys/.../0000:00:1c.0/rescan: No
such file or directory`). It is still installed: it is harmless and its failure
shows up in `systemctl --failed`. Remove it when the NIC is replaced.

The slot has no software power control:

```bash
lspci -vv -s 00:1c.0 | grep SltCap        # PwrCtrl- HotPlug-
cat /sys/bus/pci/devices/0000:00:1c.0/firmware_node/power_resources_D0    # empty
```

With no ACPI power resources and no slot power control, nothing in Linux can drop
power to that slot. The service can only ask the port to retrain. When that fails
it says so and exits non-zero:

```
pcie-nic-recovery: FAILED to recover enp2s0; this slot has no software power
control, a COLD power cycle is required
```

so `systemctl --failed` shows it and the journal names the required action.

## Detection

Two places check this now, because the monthly patch does not go through the
Ansible play:

- **`n8n-apt-upgrade.sh`, `healthcheck` branch** — this is what the monthly n8n
  job actually calls after each reboot, so it is the one that matters for the
  unattended run. It used to test only `corosync` + `Quorate`, which is exactly
  why 2026-09-01 came back `HEALTHY` with the site offline. It now also fails on
  a bridge missing a port. Detail goes to **stderr and syslog, never stdout** —
  stdout stays exactly `HEALTHY` or `NOT_HEALTHY` so the existing n8n workflow
  keeps parsing it unchanged.
- **`pve-upgrade-reboot.yml`** — the same assertion for manual rolling upgrades,
  retrying 12 × 10s to let a slow NIC settle and to give
  `pcie-nic-recovery.service` its chance.

Re-deploy the wrapper after changing it:

```bash
ansible-playbook playbooks/infra/n8n-pve-access.yml
```

To exercise the check by hand, run the script directly as root with the branch
selected explicitly. **Never** probe it through the forced-command key — sshd
ignores the client's command and runs whatever branch the script decides, so a
"harmless" test can trigger a real `upgrade` and reboot:

```bash
SSH_ORIGINAL_COMMAND=healthcheck /usr/local/sbin/n8n-apt-upgrade.sh; echo "exit=$?"
```

Note the PVE hosts ship no logs to Loki (`promtail` has never worked there — PVE 9
is Debian 13 and `rsyslog` is inactive), so nothing alerts on the
`pcie-nic-recovery` journal tag. The n8n healthcheck going `NOT_HEALTHY` is the
signal that reaches a human.

## Affected hardware

pve03 only, so far: a **Realtek RTL8125B** (`10ec:8125`, `r8169`) in the M.2 slot
of a **Lenovo ThinkCentre M900 Tiny**, on chipset root port `00:1c.0`
(`8086:a116`, Q170/Skylake). BIOS `FWKTBFA` 1.191, 2022-06-23.

This is the host that runs pfSense, so its WAN leg is the site's internet. Treat
**every** reboot of pve03, including the monthly n8n patch, as an internet outage
that needs someone on site to pull the power cord.

## Permanent fix

Replace the RTL8125B with an **Intel I226-V M.2 2.5GbE** card (~$25–40). Intel
controllers handle the reset signal properly, so a warm reboot should bring them
back without a power cycle. Budget pending as of 2026-12-14; until then the
manual cord pull is the accepted workaround.

pfSense uses a plain bridge, not PCI passthrough, so the swap is host-side only:

1. Fit the card, boot, and note its new interface name (`ip -br link`).
2. Change `bridge-ports` of `vmbr1` in `/etc/network/interfaces` to the new name
   and run `ifreload -a`.
3. Remove `pcie-nic-recovery.service` and `/etc/pcie-nic-recovery.conf`, and drop
   pve03 from `playbooks/infra/pcie-nic-recovery.yml`.
4. Prove it: reboot pve03 2–3 times and confirm the WAN comes back every time.
   With an 8-in-9 failure rate before, three clean reboots is strong evidence.

Alternatives considered and not chosen:

- **Smart plug** that n8n uses to cut AC after shutdown: it works around the
  problem instead of fixing it, and adds a dependency.
- **BIOS "Enhanced Power Saving Mode" (ErP)**: might cut standby power in S5,
  but it disables Wake-on-LAN, still needs shutdown + wake instead of reboot,
  and is unproven.
- **Excluding pve03 from the monthly patch**: declined. The user prefers to
  patch and pull the cord.
