GMW SYSTEMS HEALTH REPORT - SYNOLOGY NAS COLLECTOR
What this is, and how to check it before you trust it
=====================================================

Version 0.3.1-synology. An early release with limited field use. This file
describes the Synology collector in enough detail that you can decide whether
that is acceptable. The Windows agent has its own documentation in the top-level
README.txt.

Why this is public: GMW Systems publishes this source so existing and prospective
clients, and the people they ask to review it, can read it before trusting it. It
is not a general-purpose product and nothing here is groundbreaking; it is a
small, practical agent for the NAS devices GMW Systems deploys and supports.
Support is provided only to GMW Systems clients.


WHAT IT IS

One plain POSIX shell script, one configuration file, and no packages.

    synology/gmw-synology-health.sh   collects one report and posts it
    synology/agent.env                this NAS's ID, key and report address
    synology/agent.env.example        an empty template to copy

It is run by a DSM Task Scheduler user-defined script. It is not a package, a
service, a daemon, or a scheduled task in any other system. It reads system
state, writes one JSON file, posts it over HTTPS, and exits. Nothing stays
resident between runs.

Tested on Synology DSM 6.2.4-25556 (RS2212RP+) and DSM 7.4.1-90080
(RS1619xs+). Other DSM versions and models are not tested and are outside what
GMW Systems supports.


WHAT IT ACTUALLY DOES

  1. A DSM Task Scheduler task ("GMW Systems Health Report") runs the script, as
     root, four times a day (recommended: every 4 hours) and optionally at
     boot-up. Running as root is recommended; see below.
  2. It reads NAS health: DSM version and build, uptime, CPU and memory,
     volumes, RAID arrays, disk SMART data, btrfs scrub state, and DSM update
     availability.
  3. It writes the findings to one JSON file and posts it over HTTPS to
     GMW Systems at the address in agent.env.
  4. On success it deletes the local copy and exits.

If a post fails, an unsent report is kept in spool/ and retried on the next run.
A report the server rejects as malformed is discarded rather than retried
forever. health.log records status lines only; it never contains the key.

It supports --dry-run (print the JSON and send nothing), --fast (skip the
one-second CPU sample), and --help; see HOW TO CHECK THIS YOURSELF below.


WHY IT WANTS ROOT

Some things can only be read with root on DSM:

    - SMART health and disk attributes via smartctl
    - btrfs scrub status
    - /var/log/messages for the 24-hour disk reset count
    - the cached DSM update-check result on DSM 7.4 (/var/update/check_result/update)

Without root the script still reports OS, uptime, CPU, memory, volumes and RAID,
and leaves those root-only fields null or absent rather than guessing. The
report's meta.isAdmin field records whether the run had root. A non-root run is
honest, not broken, but the full picture needs root.


WHAT IS SENT

    DSM version and build number
    The NAS hostname
    Uptime, CPU load, and memory used
    Mounted /volumeN paths, file system, free percentage and free GB
    RAID arrays: name, level, state, active/total disks, and hot spare
    Physical disks: device name, size, health/operational status, temperature,
        power-on hours, wear percentage, reallocated/pending/uncorrectable
        sectors, command timeouts, load cycle count, and 24-hour reset count
    btrfs scrub state, last end time, and error count per volume
    DSM update check: checked, available, version, reboot type, and source
    Agent version, agent ID, report ID, collection time, and whether the run
        was elevated
    Collection errors, if any

If a section cannot be collected, the report says so rather than inventing a
value. The script writes "null" for fields it could not read.


WHAT IS NOT SENT

    File names or file contents, or anything inside shares
    User names or account details
    The key from agent.env
    Disk serial numbers or model names
    MAC address or IP address (the report contains none; our web server records
        the source address of each connection, as any web server does)

The only identifier specific to this NAS in the report is a random agent ID
issued when GMW Systems prepared it, plus the DSM hostname. GMW Systems keeps a
private list matching each agent ID to the client and NAS it was issued for;
otherwise a report would be useless to us. The report also includes the
hostname, which is visible on the network.


WHERE IT GOES

    One HTTPS POST per run to REPORT_URL in agent.env. That address, not this
    document, is what the script will actually call. Open agent.env and read it.

TLS validation is performed by curl; the script accepts no inbound connections
and starts no listener.

One honesty note: the DSM update check also runs Synology's own updater command
(synoupgrade), which contacts Synology's update service. That is the NAS's own
update mechanism asking its own question, not a second destination for your
report data. It is the same check the DSM Control Panel update page performs,
and on DSM 7 it refreshes DSM's cached update result. The report itself goes only
to the address in agent.env.


WHAT CHANGES ON THE NAS

    One folder containing the script, agent.env, health.log, spool/, and tmp/
    One DSM Task Scheduler user-defined script task
    DSM's cached update-check result, updated by Synology's own updater

No packages are installed. No service, driver, user account, or firewall rule is
added. No share or network setting is changed. The script reads system files and
the existing updater; it changes nothing else.


HOW TO REMOVE IT

Delete the Task Scheduler task, then delete the folder (it contains the script,
agent.env, log, and spool). Tell GMW Systems so the agent ID and key can be
revoked. Nothing else was registered, so nothing else needs removing.


HOW TO CHECK THIS YOURSELF

See exactly what would be sent, before installing anything:

    cd /path/to/gmw-health
    sh ./gmw-synology-health.sh --dry-run

That prints the JSON on screen and sends it nowhere. Add --fast to skip the
one-second CPU sample. You can also read the script in any editor: it is plain
shell with no obfuscation, no encoded commands, and no downloaded code.

Things worth specifically looking for:

    - any network address other than REPORT_URL in agent.env (and Synology's
      updater call)
    - any use of user names, files, or data inside shares
    - anything that hides, encodes, or downloads code
    - anything that keeps running after the script exits

We have looked for all of it and found none. If you find any, do not install
this, and tell us.

SHA-256 checksums for every file are in the release SHA256SUMS.txt, published
under https://github.com/gmwnet/gmw-systems-health/releases - open the release
whose tag matches synology-v plus the version the agent reports. agent.env is
deliberately not listed there: it is unique to each NAS.


ABOUT agent.env - PLEASE READ

agent.env contains this NAS's ID, its key, and the report address. It is stored
in clear text with mode 0600, protected by the NAS file permissions and the
account it belongs to; it is not encrypted at rest like the Windows agent's
DPAPI-sealed key. Keep it out of backups you share, tickets, and AI prompts.
Copy agent.env.example to agent.env and fill in the values.

If the key is lost or exposed, tell us: we revoke it and issue a new one, and
the old key stops working immediately.


VERSIONING

Releases use tags of the form synology-v<version>. The version reported in
meta.agentVersion must match the tag suffix with -synology appended; the release
workflow fails if they diverge. The current version is 0.3.1-synology.


NOTES FOR REVIEWERS

Claims this collector makes, each checkable in the script:

    - plain POSIX shell, no obfuscation, no encoded commands, no downloaded code
    - one outbound HTTPS POST to REPORT_URL, plus Synology's own updater check
    - no package install, no service, no driver, no new user account
    - one folder plus one Task Scheduler task
    - root is used only to read privileged health data from the NAS
    - the key is read only from agent.env and is never written to the report
    - the dry-run switch prints the exact report without sending it

Known limitations, stated rather than hidden:

    - Not code-signed. Delivery and an out-of-band SHA-256 are the substitute.
    - Early, limited field use: tested on DSM 6.2.4 and 7.4.1.
    - Synology-specific: it reads DSM paths and tools, not generic Linux.
    - Full data needs root; a non-root run reports nulls for the root-only fields.
    - The report includes the NAS hostname.
    - No auto-update; a new version means replacing the script and re-running
      the task.
    - The DSM update check calls Synology's update service in addition to
      posting the report.


QUESTIONS

GMW Systems LLC

To confirm that this bundle is genuine, use the contact details you already have
for us - not details printed in this document. The source is published under the
MIT licence.
