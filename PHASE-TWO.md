# Checkpoints 06-11: Arc, observability and optional alerts

These are **prepared scripts with offline tests**, not a claim that your estate
has already been onboarded or monitored. Finish installing RHEL in checkpoint 05
before running checkpoint 06. No phase-two script is run automatically.

## Execution model

Continue using [Start-Deployment.ps1](Start-Deployment.ps1) on your own PC.
The [phase-two coordinator](checkpoints/06-10-PhaseTwo.ps1) handles Azure scope,
bundle preparation, receipt validation and local state. Related Azure operations
are in [PhaseTwo.ps1](shared/PhaseTwo.ps1) and [Monitoring.ps1](shared/Monitoring.ps1).

Guest-facing tasks run **interactively on the Hyper-V host**, not through Azure
command payloads. Windows passwords stay in memory and go through PowerShell
Direct. SSH handles RHEL authentication and sudo. Arc uses interactive
device-code sign-in, not service-principal secrets. Never enable transcripts,
screen recording or debug logs during authentication.

For checkpoints 06, 07, 08 and 10:

1. On your PC, run the chosen checkpoint, for example:

   ```powershell
   .\interactive-deployment\Start-Deployment.ps1 -Checkpoint 6
   ```

2. The script prints a **bundle folder**, under the ignored
   `.local\<subscription>\<resource-group>\<prefix>\phase-two\bundle`.
   Copy that entire folder to the Azure host, for example `F:\Build\phase-two`.
   Use an organization-approved transfer mechanism; the scripts do not create
   public storage or upload the bundle. Basic Bastion does not provide native
   file transfer; an approved HTTPS download/staging service is one option.
   The bundle contains code, non-secret scope settings and result receipts,
   not credentials, the private environment file or installation media.
3. Connect through Bastion. Open **elevated Windows PowerShell** on the host:

   ```powershell
   Set-Location F:\Build\phase-two
   .\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 6
   ```

4. Copy only the generated `results\6.json` back to the corresponding PC bundle's
   `results` folder, and rerun local checkpoint 6. Do not edit the receipt.
5. Repeat for each checkpoint. Copy the **refreshed bundle** to the host each
   time, retaining the matching earlier result files. New request IDs and
   verification timestamps are needed by later host steps.

Checkpoint 09 is entirely local. Use the same `-Checkpoint` selector for 7-10.
When changing machines, always verify which console you are using.

## Prerequisites and boundaries

- One operator at a time; no scripts are a distributed deployment lock.
- All five guests installed, booted and reachable, with the sizing and static
  addresses from earlier checkpoints. No automatic start, rebuild or resize.
- Windows guest `labadmin` passwords; RHEL `labadmin` SSH access and sudo.
- Windows OpenSSH Client (`ssh.exe` and `scp.exe`) available **on the host**.
  Install the optional capability through your approved Windows feature process
  if absent; these scripts do not change host features or restart it.
- Before accepting an SSH host key, compare its fingerprint with
  `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` at the RHEL console.
  No SSH trust checking is disabled. Authentication prompts may repeat.
- Authorized RHEL repositories/entitlements configured inside Linux before
  checkpoint 07 (agent dependencies, including Python if absent) and checkpoint
  08. Red Hat account details are not requested or copied by scripts.
- Authorized SQL Server 2019 **Enterprise Core** ISO on the host for checkpoint
  08 by default, or **Developer** ISO with the explicit host option
  `-SqlEdition Developer` for non-production development/testing only.
  Evaluation media are not supported; editions are not silently substituted. SQL licensing and
  license-term acceptance require your approval; the scripts do not provide a
  license or enroll SQL in Arc PAYG.
- Your Azure account needs Arc onboarding permissions, resource/extension
  management and tag permissions in the group, plus Log Analytics query access.
  Arc device-code sign-in may be needed for each machine. Conditional Access
  must permit the chosen sign-in method; if blocked, stop and use an approved
  onboarding method rather than weakening policy.
- Required providers must already be registered: `Microsoft.HybridCompute`,
  `Microsoft.GuestConfiguration`, `Microsoft.HybridConnectivity`,
  `Microsoft.Insights`, plus earlier foundation providers. Missing registrations
  are reported; RBAC and subscription settings are not changed automatically.
- Public Azure cloud and public endpoints only. Proxy/private-link/sovereign
  environments require a separately designed configuration.

## 06: verify estate and prepare Arc

The local step checks host ownership and blocks active/unknown managed guest
builds. The host step checks all five running VMs, CPU/RAM, generation, lifecycle
and switch settings. Windows checks include identity, IP, gateway, outbound
HTTPS and unattended-answer-file removal. RHEL checks identity, version 9.4,
static IP/gateway, HTTPS and enforcing SELinux.

Only after these checks, `PREPARE` approves the evaluation-only host
`MSFT_ARC_TEST` setting and narrow IMDS egress blocks on Windows and Linux.
Existing incompatible named Windows firewall rules fail rather than being
overwritten. Both blocked metadata access and working general HTTPS are checked.
Partial changes are retained on failure and verified on a rerun.

Installing Arc on the outer Azure VM is **lab evaluation only**, not a supported
production pattern. This workflow deliberately **keeps WindowsAzureGuestAgent
enabled**: it never invokes the old disguise script, disables agents or restarts
the host. An optional agent cutover/reboot is a separate maintenance decision,
not part of these checkpoints. Earlier Azure VM Run Command checkpoints retain
their transport.

## 07: onboard and prove Arc management

`ONBOARD` approves installation of missing Arc agents and connection of all six
machines. Windows MSI signatures must be valid Microsoft signatures. Linux
downloads Microsoft's published installer over HTTPS. Existing registrations
must match the exact tenant/subscription/group/name/region; no disconnect,
reconnect or identity adoption is attempted automatically.

The host and four non-SQL guests use the configured primary region. New SQL
guest Arc plans default to **Malaysia West** (`malaysiawest`). Existing bundles
retain their saved region, including the original Southeast Asia design.
Review this before approving; the resource-group region does not override Arc
resource location. WIN2025 uses its full 16-character name.

To change an existing plan **before SQL2019-GUEST has been onboarded**, stop
any running host onboarding script, then run on your PC:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 7 -SqlArcRegion malaysiawest -RefreshHostStep
```

The script checks Azure for an existing SQL Arc resource and refuses a region
change if one exists. It preserves the completed checkpoint 06 request, creates
a fresh checkpoint 07 request, and invalidates later acceptance. Copy the
refreshed bundle to the host before resuming checkpoint 07. Already registered
matching host/guest agents are verified without reconnecting; only unregistered
SQL uses the new region. Copy its new result back to the PC as usual.
Changing only the host copy or editing receipts is not supported.

`-SqlArcRegion southeastasia` remains available for the original lab design.
This option controls the Arc resource location, not the VM's physical location,
workspace region or SQL licensing. Later optional SQL Arc management features
have their own regional prerequisites; the legacy lab-kit SQL Arc enablement
script still expects Southeast Asia and is not deployed by checkpoints 06-10.

After importing the receipt, the PC verifies six Connected Azure resources,
merges and reads back tags, then executes a nonce-based harmless Arc Run Command
on each machine. Exit zero alone is insufficient; the expected output must
match. Temporary command records are deleted; cleanup failures are explicit.
Probe commands receive `Environment=Lab`, `Workload=ArcMonitor` and deployment
ownership tags at creation time, including in subscriptions requiring tags by policy.
The PC prints each provider/machine operation and polls each asynchronous probe
every 10 seconds, for up to five minutes after submission. The guest execution
limit is 120 seconds; Azure CLI submission/deletion can take additional time.
A probe still pending at the wait deadline fails acceptance and is retained for
inspection in the machine's Arc Run command page. Review that command before
retrying; never launch concurrent checkpoint copies.

If Arc Run Command is unavailable, you may explicitly omit only the PC probes:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 7 -SkipArcProbe
```

This still requires a valid host onboarding receipt and verifies all six machines
are Connected with the expected scope, region, ownership and tags. Local state
and the bundle plan record `arcRunCommandVerification=Skipped`, not Verified.
Checkpoint 08 can proceed because its guest tasks use PowerShell Direct/SSH,
not Arc Run Command. Checkpoint 09 still requires AMA and fresh telemetry.
The switch applies only to checkpoint 07 and must be supplied on each run where
probes should be omitted; the default continues to probe. It does not cancel or
delete previously submitted commands; review any retained probes separately.

Only the three Windows neighbours receive `cluster=WIN-CLUSTER-01` (a monitoring
group, not Windows failover clustering).

## 08: configure workloads

On the host, `WORKLOADS` approves SQL disks, installation/license terms and
collectors, plus RHEL packages/services. SQL data/log VHDXs are dynamic 64/32 GiB
on the existing host disk. Only unambiguous blank disks are initialized;
existing mismatched volumes, unknown attachments and orphan VHDXs block changes.
For a uniquely selected blank non-system disk, Windows offline/read-only flags
are cleared before initialization, then identity, RAW state, size and writable/
online status are read back. No global SAN policy or existing volume attributes
are changed; failure to make the selected disk writable stops initialization.
The guest checks GPT/NTFS, labels, 64-KiB allocation units and sector size.
Additional disks are not independent Azure storage arrays.

The authorized SQL ISO is copied through PowerShell Direct and its copied hash
is compared with the source (a transfer check, not independent media
authentication). Existing engines must match SQL 2019 and the selected edition
(Enterprise Core by default, Developer only when explicitly selected).
Setup is Microsoft-signature-checked and its product version must be 15.x;
the bootstrap executable's file version can start with `2019.0150` instead.
A requested restart blocks completion
until you perform a planned **guest-only** restart and rerun. No automatic
restart is performed. The existing SQL collector installer creates its
least-privilege collector account, demo databases and scheduled task; enter the
**same account password on reruns**. It sets the SQL memory ceiling to 80% of
guest RAM after a headroom check and verifies fresh JSON output.
The continuous collector task allows battery power, does not stop on a power
transition, and starts when available. Verification waits up to two minutes for
a Running task and a newly written, parseable JSON row; old log files do not
count. Failure reports the task state, hexadecimal LastTaskResult and collector
errors. `0x00041303` means the task has not run, not that SQL must be reinstalled.
If task History reports `0x80070569` (Win32 1385), the account lacks the required
logon type. With authorization to change local user rights, copy
[Grant-SqlCollectorBatchLogon.ps1](host/Grant-SqlCollectorBatchLogon.ps1) to the
host and run it in elevated PowerShell:

```powershell
.\Grant-SqlCollectorBatchLogon.ps1 -ExpectedHostName vm-yourprefix
```

Replace `vm-yourprefix` with the actual host name. This standalone repair asks
for guest `labadmin` credentials, grants only `SeBatchLogonRight` to the existing
collector account through PowerShell Direct, and requests a task start.
It preserves existing rights, deny policies and passwords. Organization policy
or a deny assignment can still prevent startup; do not remove those rules
without administrator approval. Rerun checkpoint 08 after the task starts to
complete log verification and save its receipt.

RHEL installs nginx/curl/sysstat/Python using your configured repositories,
enables nginx and the HTTP/disk observers, and verifies HTTP 200, active services
and log output. SELinux/firewalld remain enabled. HTTP latency remains a **local
observer log**; the supplied DCR ingests Linux disk logs, not the HTTP log.

Workloads have independent receipt progress. To complete them separately:

```powershell
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 8 -Workload RHEL
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 8 -Workload SQL
```

For the no-cost, non-production Developer alternative, download
[Microsoft's SQL Server 2019 Developer installer](https://go.microsoft.com/fwlink/?linkid=866662)
on the host, select **Download Media > ISO**, and save the ISO on the host.
Do not perform a Basic/Custom installation through that downloader.
Then run this instead of the default SQL command:

```powershell
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 8 -Workload SQL -SqlEdition Developer
```

The script requests the actual host ISO path and displays the non-production
licensing warning before approval. It validates the installed edition and major
version after setup; signature and version checks are unchanged. Existing
mismatched engines fail rather than being converted or reinstalled. This
alternative supports the collectors and contention lab, not an Enterprise Core
licensing demonstration; no SQL Arc PAYG is enabled. Keep passing the same
`-SqlEdition Developer` option on SQL reruns.

If upgrading a bundle created before Developer support, rerun local checkpoint
08 **without** `-RefreshHostStep` to regenerate the bundle code. Copy its updated
`host` folder (including `assets`) over the host bundle's `host` folder.
Retain the host's existing `plan.json` and `results` folder so successful RHEL
progress is not overwritten by an older PC copy. A matching, unexpired RHEL part
is retained when SQL is run separately; the SQL edition is recorded in the
checkpoint 08 receipt and preserved on subsequent RHEL-only runs.

Both must pass with the same bundle/request before local acceptance. A failed
other workload does not erase the successful part's timestamp.

## 09: enable and validate monitoring

Run on the PC:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 9
```

`MONITOR` approves AMA, two custom-table schemas, four prefixed DCRs and their
associations, and a focused CPU/SQL-memory/Linux-disk workbook. The original
large workbook includes optional SQL Arc and Change Tracking dependencies;
this focused workbook does not pretend those features are deployed.

Payloads are generated from existing repository definitions with your actual
workspace ID/region. Repository source JSON is not rewritten. Existing
unowned DCR/workbook collisions fail; approved owned DCR definitions and table
schemas are intentionally updated. Associations pointing elsewhere are not
silently repurposed. Taggable resources carry `Workload=ArcMonitor` and
`Environment=Lab` plus ownership tags. AMA extensions receive these tags at
creation time, so required-tag policies can evaluate them before deployment.
Association/table child resources without tag support do not receive unsupported tags.
Existing AMA checks accept both nested `properties` and flattened Azure CLI
responses, but still require the Microsoft publisher and `Succeeded` state.
Association discovery uses the ARM REST API directly, including pagination,
rather than the Azure CLI `monitor data-collection` command group.
Telemetry queries also use `az rest` with the Log Analytics query API rather
than dynamically installing the `log-analytics` CLI extension. Query errors,
partial-result errors and malformed responses fail verification explicitly;
valid responses with missing telemetry continue the ingestion wait.
The workbook separates guest CPU utilization (%), host hypervisor utilization
(%), and Hyper-V virtual-processor scheduling wait by guest (nanoseconds).
These counters must not share a single value axis: scheduler wait and processor
frequency would otherwise dwarf CPU percentages. Scheduling wait is collected
on the host but attributed using the guest name in each virtual-processor
instance. The charts use a rolling 30-minute window; use workspace Logs with
an explicit test time range for older runs. Rerunning checkpoint 09 updates the
same workbook without requiring a new load test.
Progress messages identify each workspace/agent/rule/association/workbook/query
operation. AMA installation uses Azure CLI's synchronous provisioning wait and
may take several minutes per machine without intermediate console output.
While waiting, inspect that machine's **Arc > Extensions** page; do not start a
second checkpoint concurrently. The 20-minute telemetry wait begins only after
the configuration operations finish.

The final query waits up to 20 minutes for data within the last 10 minutes:
Heartbeat and Perf on all six exact Arc resource IDs, host Hyper-V dispatch-wait
counters, SQL performance counters, and both SQL-memory/Linux-disk custom tables.
Query errors fail explicitly; missing data times out with a Failed state, not
Completed. Fix the issue and rerun checkpoint 09. It does not backfill old data.
Ingestion and retention incur Azure charges.

Checkpoint 09 does not deploy alerts, email, SQL Arc extension/PAYG, Grafana,
Update Manager, Change Tracking, report automation or customer policy changes.
Optional checkpoint 11 adds only the three alerts and email group described below.

## 10: optional bounded contention demonstration

Prepare locally, copy the refreshed bundle, then run on the host:

```powershell
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 10 -Seconds 240
```

Monitoring must have been verified by checkpoint 09 in the copied bundle;
that verification no longer expires after 30 minutes. It is not a live health
check: inspect recent telemetry before a demonstration and rerun checkpoint 09
if collection appears broken. The scene requires the
E8 configuration and eight actual host logical processors. D16 is refused:
12 busy guest vCPUs do not oversubscribe 16 host vCPUs; there is no automatic
resize or more aggressive load.

`LOAD` approves 30-900 seconds of four bounded workers on each of the three
Windows neighbours. SQL stays running; RHEL nginx and observers are checked
before and after. Only recorded worker PIDs with matching creation times are
cleaned up. Each worker also self-expires if the console is interrupted.
Cleanup errors are reported, not converted into success.

Copy the result back and rerun local checkpoint 10 to save its observation
window. Completion means the bounded scene ran and cleanup checks passed,
**not** that a particular CPU-wait or response-time threshold was achieved.
Compare the recorded UTC window with a quiet baseline in the workbook.

## 11: optional alerts and email

After local checkpoint 09 is Completed for the same bundle, run **on your PC**:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 11
```

No host bundle copy or rerun of the CPU scene is required for configuration.
The [alerts checkpoint](checkpoints/11-Alerts.ps1) reuses the repository's
three selected [alert payloads](../lab-kit/alerts/), preserving their
operational lookbacks, severity and automatic resolution settings:

- **Host CPU:** average hypervisor logical-processor `_Total` utilization
  greater than 80% over a 10-minute lookback.
- **Per-guest scheduling wait:** P95 virtual-processor dispatch wait over
  five minutes, split by guest, above the calibrated threshold in nanoseconds.
- **Missing heartbeat:** more than ten minutes since the last heartbeat for
  any of the six exact Arc resource IDs. The query searches one day back and
  treats a machine with no heartbeat in that window as missing.

All three evaluate every five minutes and use the exact lab workspace.
They are lab starting points, not a production policy or a guarantee that
every individual sample continuously exceeded a threshold.

### First-run calibration and approval

1. Stop the CPU scene and leave the lab quiet for at least 15 minutes.
2. Enter **one email address** you are authorized to notify.
3. Type `CALIBRATE` to confirm that the window is quiet. The script queries
   the last 15 minutes through the Log Analytics REST API. It requires fresh
   scheduling-wait coverage for all five guests over at least 12 minutes and
   at least ten distinct minute buckets per guest. Host CPU needs at least
   ten samples, an average below 50%, and a peak below 80%. These guards reject
   missing/stale evidence and obvious load; your quiet-window confirmation
   is still required.
4. The wait threshold is rounded up to **three times the highest quiet
   per-guest P95 dispatch wait**, not the previous author's fixed threshold.
   The approved baseline and timestamp are reused on retries; the script
   never recalibrates silently while the lab is busy.
5. Review the printed recipient, thresholds and generated local payloads.
   Type `ALERTS` to approve resource creation, recurring alert-evaluation
   charges, and real email notifications. Action Group creation itself may
   send an Azure-generated subscription/membership message.

The script creates `ag-<prefix>-lab` (global location, one email receiver,
common alert schema) and `hv-host-cpu-high-<prefix>`,
`hv-guest-contention-high-<prefix>`, `hv-heartbeat-missing-<prefix>` in the
selected resource group. All receive the existing required/ownership tags.
Azure Policy still determines whether global Action Groups are permitted.
`Microsoft.Insights` must already be registered. The operator needs rights to
query the workspace and read/create Action Groups and scheduled query rules;
no provider registration, RBAC or policy changes are performed.

### Recovery and verification boundaries

Settings, approved calibration, generated payloads and checkpoint state live
under `.local\<subscription>\<resource-group>\<prefix>\alerts\`. This includes
the recipient address: it is local, git-ignored configuration, not a secret
store and not part of the host bundle. Do not share that folder unreviewed.
Existing local deployment defaults and phase-two receipts are not modified.

Reruns read Azure again and preserve matching owned resources. Location casing
is ignored (`Global` and `global` are equivalent); a different location is not.
Unowned name
collisions, changed criteria/recipient/actions, disabled receivers and extra
notification channels fail before attaching anything. Existing definitions
are not overwritten; review intentional configuration changes separately.
If creation partially succeeds, rerun checkpoint 11: approved settings are
retained and only missing resources are created. No rollback deletes resources
or disables a partially created rule. Do not run installers concurrently.

Completed means **configuration read-back passed**, not that an email arrived
or a real incident fired. State deliberately records `notificationDelivery`
and `alertLifecycle` as `NotVerified`. To verify separately:

1. Azure Monitor > Alerts > Action groups > `ag-<prefix>-lab` > **Test**.
   Review the single email receiver, choose a **Log Alert V2** sample and send
   it explicitly. Check the inbox/spam folder and Azure's test result. A sample
   verifies only that notification path, not a KQL condition.
2. For a real contention rehearsal, check that telemetry is still arriving,
   then prepare a new checkpoint 10 request:

   ```powershell
   .\interactive-deployment\Start-Deployment.ps1 -Checkpoint 10 -RefreshHostStep
   ```

   Copy the refreshed bundle to the host. Run the host command below, approve
   `LOAD`, and keep the existing 15-minute safety limit:

   ```powershell
   .\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 10 -Seconds 900
   ```

   A four-minute scene may not trigger a ten-minute CPU rule. Fifteen minutes
   gives the normal lookback/evaluation more opportunity, but ingestion,
   evaluation timing and actual measurements mean firing is not guaranteed.
3. In Azure Monitor > Alerts, check actual **Fired** and subsequently
   **Resolved** instances, their UTC windows and affected guest dimensions.
   Verify email delivery independently. Do not lower operational thresholds
   just to claim a successful rehearsal. Do not disable agents or stop
   workloads to test the heartbeat rule without a separate approved exercise.

The three-rule subset is intentional; the other 14 repository rules, Copilot
Observability Agent, Grafana and report automation remain outside this checkpoint.
See the [full alert guide](../docs/setup/19-alerts.md) for concepts and the
distinction between configured rules, sample notifications and real incidents.

## State and recovery

Earlier checkpoint state is never manually marked Completed. In particular,
checkpoint 05 can remain `AwaitingInstallation`: checkpoint 06 independently
verifies the installed OS rather than rewriting the guided-install receipt.

Phase-two local state is `phase-two\<number>-state.json`; imported host receipts
are `phase-two\bundle\results\<number>.json`. `AwaitingHost` means preparation
only. Scope/bundle/request identity, exact machine coverage, Completed status
and timestamps must match; normal receipts expire after 24 hours.
Receipts are operator-controlled evidence, **not signed attestations**.

If a host receipt failed, rerun the same host checkpoint and copy its replacement
result. Do not request a new bundle merely to retry a partial workload. If proof
is stale or you deliberately want a new execution:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 6 -RefreshHostStep
```

Substitute the desired checkpoint number. A fresh request archives that result,
invalidates later request IDs/local acceptance, and requires a refreshed host
bundle. Earlier foundation/host/guest state is untouched. Never fabricate
Completed flags or edit receipts to bypass a failed verification.
