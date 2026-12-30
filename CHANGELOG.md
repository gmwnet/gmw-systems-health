# Changelog

Versions follow the tag in this repository, and `$AgentVersion` in `HealthReport.ps1`
must match the tag exactly. The release workflow fails the build if they diverge, so the
number a client sees in a report is the version they actually have.

The Synology NAS collector (`synology/gmw-synology-health.sh`) has its own version
line, tagged `synology-v<version>`. Its `meta.agentVersion` (`<version>-synology`)
must match the tag suffix, and the same release workflow fails if they diverge.

## 0.2.0 - 2026-12-30

Three additive read-only sections; `schemaVersion` stays 1.

- `software` — installed software inventory from the uninstall registry:
  name, version, publisher. Hidden components, patches and update entries are
  skipped; per-user installs from loaded user hives are included. Install
  paths, product codes, registry keys and SIDs are never sent. Sorted and
  capped at 500 entries.
- `defenderThreats` — Defender detection history for the last 30 days (time,
  threat name, severity/category IDs, action success, status ID) plus quick
  and full scan state (start/end, age, overdue, required, signature version).
  Defender process names and resource paths are deliberately dropped.
- `securityProducts` — registered antivirus products from Windows Security
  Center and known third-party management / remote-access products (Datto,
  RocketCyber, Webroot, Splashtop, Kaseya VSA, PC Therapist, DWService,
  TeamViewer, AnyDesk, Glance and others) matched across uninstall entries,
  services, drivers, scheduled tasks and running processes. Evidence names
  only; paths are matched on but never sent.
- No change to existing sections or to where reports are sent.

## Synology collector 0.3.1-synology - 2026-12-27

First public release of the Synology NAS collector (`synology/gmw-synology-health.sh`).

- One plain POSIX shell script with an `agent.env` file, run by a DSM Task Scheduler
  user-defined script (root recommended); it collects one report, posts it to the
  same portal endpoint as the Windows agent, and exits.
- Collects DSM version/build, hostname, uptime, CPU/memory, mounted volumes, RAID
  arrays with hot-spare handling, btrfs scrub state, physical disk SMART data,
  24-hour disk reset counts, and DSM update availability.
- DSM update check supports DSM 6 (`synoupgrade --check-smallupdate` plus the
  `autoupdate.notify` fallback) and DSM 7.4 (`synoupgrade --check` plus the JSON at
  `/var/update/check_result/update`).
- Root-only data (SMART, scrub, disk resets, DSM 7 update result) is left null on a
  non-root run; the report records `meta.isAdmin`.
- `synology/README.txt` documents what is sent, what is not sent, the extra Synology
  updater call, root requirements, and how to remove the agent.

## 0.1.8 - 2026-11-30

BitLocker absence is a fact, not a collection failure.

- `security.bitLockerAvailable` records whether the BitLocker management cmdlets are
  present. Windows Server can be installed without the BitLocker feature, in which case
  `Get-BitLockerVolume` does not exist. That used to raise `CommandNotFoundException` and
  put a healthy server into Attention; the section now returns an empty `bitLocker` list
  and `bitLockerAvailable: false`, with no collection error.
- No change to what is collected where the cmdlets are present, or to where reports are
  sent.

## 0.1.7 - 2026-11-22

Pending updates now carry a release date, so a count can be judged.

- Each pending update includes `releasedUtc`, from the update client's
  `LastDeploymentChangeTime`. A count on its own is not a health signal: three updates released
  yesterday is a normal Tuesday, one still uninstalled six weeks later is a machine that is not
  patching. The portal flags by **age** now, not by count.
- Optional **driver** updates are separated from real ones server-side. Windows does not
  install those automatically on most policies, so they sit pending forever on healthy
  machines - counting them was a permanent false alarm.
- No change to anything else collected, or to where it is sent.

## 0.1.6 - 2026-11-22

Correct fix for the array shape. **0.1.5 was wrong** - do not deploy it.

- 0.1.5 tried to fix the collapsing array in `Collect` with `Write-Output -NoEnumerate`.
  That does not emit an array, it emits a PSObject wrapping one, which serialises as
  `{"value": [...]}` - so `services` and `windowsUpdate.history` came back wrapped while
  `security.bitLocker` was still a bare object. Worse than the bug it replaced.
- The array is flattened **before** `Collect` sees it: PowerShell enumerates a value returned
  from a script block, so `@($one)` arrives as a bare object. The fix therefore has to be at
  the six sections that return lists - `activation`, `diskHealth`, `windowsUpdate.history`,
  `security.firewall`, `security.bitLocker`, `services` - each now writing `,@(...)`.
- The leading comma is load-bearing and documented in `Collect`'s help, including the count,
  so a seventh list section does not silently reintroduce the bug.
- No change to what is collected or where it is sent.

## 0.1.5 - 2026-11-22

The install folder can remove itself.

- `Install-HealthReport.ps1` and `Uninstall.cmd` are now copied into the install folder
  alongside the collector. Until now only the collector was copied, so once the zip and its
  extracted folder were deleted - which `README.txt` tells the reader to do - a machine was
  left with a scheduled task and **no supported way to remove it**. The README promised
  "Run Uninstall.cmd as administrator" and there was no such file.
- Found while uninstalling a real machine, not by reading the code.
- No change to what is collected, where it is sent, or the footprint: still one folder plus
  one scheduled task, now with its own removal tool inside it.

## 0.1.4 - 2026-11-22

Install folder renamed.

- The folder is now `C:\ProgramData\GMWSystemsHealth`. It was `WindowsHealthReport`, which
  reads like a Microsoft component sitting in a directory full of vendor folders, so a human
  looking for "the GMW thing" would not find it. Nothing else changes: still one folder plus
  one scheduled task.
- The installer refuses to run when the old `WindowsHealthReport` folder is still present,
  and prints the uninstall command for it. That older install has its own sealed key and
  scheduled task, so installing alongside it would leave two agents reporting under one agent
  ID - and the old key has been revoked, so it would fail silently as 401s.
- Upgrading from 0.1.3 or earlier therefore means: uninstall the old copy first, then install
  this one. There is no in-place migration, because nothing is deployed at scale yet.

## 0.1.3 - 2026-11-22

Schema fix, found by comparing two machines' reports.

- A section that returns an array now stays an array on the wire. PowerShell unrolls an
  array returned from a function, so `security.bitLocker` serialised as an **object** on a
  machine with one volume and an **array** on a machine with two - one field, two types, and
  the single-volume case is the common one. Fixed in `Collect` with `-NoEnumerate`, which
  covers every array-valued section at once rather than patching the field that happened to
  show it.
- Consequence also fixed: an **empty** array used to unroll to nothing and become `null`, so
  "no volumes" and "collection failed" were indistinguishable. They are now `[]` and `null`.
- README: the manual uninstall command now includes `-ExecutionPolicy Bypass`. Without it the
  documented command fails on a stock Windows machine, where the default policy is
  `Restricted` and refuses any .ps1. `Uninstall.cmd` already passed it; the prose did not.
- No new network destinations, no new data, no change to what is collected.

## 0.1.2 - 2026-11-22

Second review, this time of the README against the scripts.

- `collectionErrors` no longer carries the exception message. 0.1.1 replaced path-like
  substrings with `<path>`, but the pattern stopped at the first space, so
  `C:\Users\Jane Smith\AppData\...` came out as `<path> Smith\AppData\...` - a name
  fragment. Rather than widen a regex that cannot be trusted to catch every shape of path,
  the text is not sent at all. The report records the section, the exception type and the
  HRESULT.
- README: the endpoint section no longer presents the production address as the one this
  bundle uses. It told the reader to stop if `provision.json` disagreed, which is exactly
  what a development bundle does. The section now names the production address for
  production deployments and states that a `gmwtest.net` address means a development build.

## 0.1.1 - 2026-11-22

Scheduling fix, found by an independent review of a bundle before it was installed.

- The installer now registers the SYSTEM scheduled task by default. Registering it used to
  require an explicit `-Task`, which `Install.cmd` never passed, so a bundle installed
  through the documented path proved one report and then never ran again. On the server
  that is indistinguishable from a healthy machine. `-Task` is still accepted; `-NoTask`
  provisions without a task, for inspecting an install by hand.
- `Install.cmd` now passes `-Task` explicitly as well, so the documented path schedules even
  if the installer default ever changes back.
- No collector logic change other than diagnostics: a failed section now reports a message
  with local file paths replaced by `<path>` and truncated to 200 characters. Exception
  messages can carry profile paths, and that field is the only free text in the report.
- `$AgentVersion` moves so a report shows which build a machine is running.

## 0.1.0 - 2026-11-22

First working agent.

- Collector covering OS and build (UBR), activation, hardware capability, memory, CPU,
  storage and volume free space, disk reliability counters, Windows Update policy plus
  pending updates and 15-entry history, pending-reboot flags, Defender/firewall/Secure
  Boot/TPM/BitLocker, a fixed service watchlist, and 24-hour system error counts by
  provider name only.
- Read-only. Collects and reports; changes nothing. No thresholds and no verdicts - those
  belong on the server so they can be corrected without redeploying a fleet.
- Privacy: the only identifier transmitted is a random GUID issued at registration. No
  computer name, username, domain, hardware serial, UUID, machine GUID, model name, volume
  label or timezone. Event log text is never transmitted, only provider names.
- One JSON document per run, UTF-8 without a BOM, single-line, all timestamps at second
  precision in `yyyy-MM-ddTHH:mm:ssZ`.
- Spool: a report is written to disk before the POST and deleted only on a 2xx, so an
  outage, a reboot or a crash cannot lose data. 400/413/415 discard; 401/403/429/5xx and
  network failures retain. Capped at 50 files.
- Runs as a scheduled task, never a service. Nothing stays resident, nothing listens on a
  port, and removal is: stop the task, delete the folder.
- Installer provisions from a server-minted bundle, seals the key with DPAPI to the local
  machine, hardens the install folder to SYSTEM + Administrators, self-checks, wipes and
  deletes the provisioning file, and optionally registers the SYSTEM task.
- No registry keys, no MSI, no service registration, no Add/Remove Programs entry.
