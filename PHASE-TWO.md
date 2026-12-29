# Checkpoints 06-11: Arc, observability and optional alerts

These are **prepared scripts with offline tests**, not a claim that your estate
has already been onboarded or monitored. Only selected guests must be installed
and reachable; checkpoint 05 is optional unless you select RHEL.
No phase-two script is run automatically.

## Small demos and adding guests later

The host is always a participant. New phase-two plans discover the five known
guest names on the host at checkpoint 06 and ask you to explicitly select one or
more running guests. For example, choose `WIN2022-GUEST,WIN2025-GUEST-01` for
**host + Windows Server 2022 + Windows Server 2025**, without Windows 2019, SQL
or RHEL. Hyper-V heartbeat is displayed as an indication, not proof of OS
installation. The interactive host verification still checks every selected OS.
An absent, stopped, misconfigured or unreachable selected guest is an error,
never a silent skip.

From the checkout in Cloud Shell PowerShell or on your PC:

```powershell
.\Start-Deployment.ps1 -Checkpoint 6
```

Continue through checkpoints 06 and 07 using their host steps and receipts.
Checkpoint 08 records workload installation as `NotApplicable` when neither SQL
nor RHEL is selected, so it needs no host execution in a Windows-only demo.
Run checkpoint 09 for AMA, DCR associations, participant-scoped workbook panels
and verified telemetry. Applicable alerts remain available through checkpoint
11; quiet-baseline calibration covers only selected guests.

To add another Windows guest later:

```powershell
.\Start-Deployment.ps1 -Checkpoint 4 -GuestName WIN2025-GUEST-01
.\Start-Deployment.ps1 -Checkpoint 6 -SelectGuests
```

Confirm the expanded list, then repeat checkpoints 06-09. Matching agents and
guests are verified, not rebuilt or reinstalled. A new participant revision
invalidates old receipts and later checkpoint acceptance, including monitoring;
completion always describes the current selection, not the entire estate.
Rerun checkpoint 11 after monitoring to recalibrate and reconcile owned rules.
Rules must match the saved previous definitions before a selection change can
update them. Interrupted reconciliations can be retried.

Existing plans without a participant list retain full-estate behavior until
you explicitly use `-SelectGuests`. Deselection never disconnects an agent,
removes a DCR association, stops a VM or deletes an Azure resource. Such resources
may continue collecting data/incurring costs; workbook/acceptance queries cover
only the selected machines. Existing alert rules remain active until you
explicitly reconcile them at checkpoint 11.

## Execution model

Continue using [Start-Deployment.ps1](Start-Deployment.ps1) on your own PC or
in Azure Cloud Shell PowerShell.
The [phase-two coordinator](checkpoints/06-10-PhaseTwo.ps1) handles Azure scope,
bundle preparation, receipt validation and local state. Related Azure operations
are in [PhaseTwo.ps1](shared/PhaseTwo.ps1) and [Monitoring.ps1](shared/Monitoring.ps1).

Guest-facing tasks run **interactively on the Hyper-V host**. The initial
read-only Hyper-V inventory uses Azure VM Run Command; it does not authenticate
to guests or install anything. Windows passwords stay in memory and go through PowerShell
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
   Use an organization-approved transfer mechanism, or enable the Run Command
   or authenticated Blob workflow below. Basic Bastion does not provide native file transfer.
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

## Optional Run Command transfers

For small script bundles, `-UseRunCommandTransfer` avoids storage networking
and repeated bundle/receipt copying. Manual transfer remains the default;
the existing `-UseBlobTransfer` option is unchanged. Choose only one transfer
switch per invocation. Run Command transfer is supported on local checkpoints
06, 07, 08 and 10; Windows-only checkpoint 08 is still local/`NotApplicable`,
and checkpoints 09 and 11 do not need a host bundle.

From your up-to-date PC/Cloud Shell checkout:

```powershell
.\Start-Deployment.ps1 -Checkpoint 6 -UseRunCommandTransfer
# To change an existing guest selection:
.\Start-Deployment.ps1 -Checkpoint 6 -SelectGuests -UseRunCommandTransfer
```

The coordinator copies allowlisted scripts and the validated, non-secret plan
through **Azure VM Run Command**, checks the reconstructed content, and prints
the host folder and commands. No storage initialization, host Git checkout,
host-side transfer CLI or transfer-specific host Azure login is needed.
Existing guest credential prompts, approvals and Arc device-code sign-ins
remain interactive and unchanged.

Connect through Bastion and run the printed commands in **elevated Windows
PowerShell**. The folder is under the host's
`$env:ProgramData\InteractiveDeployment\Transfers\<transfer-id>\bundle`:

```powershell
Set-Location '<printed-host-bundle-folder>'
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 6
```

Then rerun the same local command:

```powershell
.\Start-Deployment.ps1 -Checkpoint 6 -UseRunCommandTransfer
```

It retrieves and validates `results\6.json` automatically. There is no host
`Upload` command or manual receipt copy. Repeat with checkpoint 07, applicable
workload checkpoint 08, and optional CPU checkpoint 10. Run Command only
transfers files; it never runs the onboarding/workload/CPU script for you.

Checkpoint 07 automatically receives the matching accepted checkpoint 06
receipt. Checkpoint 08 retries reuse the same host folder so partial SQL/RHEL
progress is retained. Failed/partial receipts report their status but cannot
complete the local checkpoint or replace the last good local receipt.
Finish/retry the interactive host work in that same folder, then rerun locally.
Local receipt identity, selection, freshness and workload checks still apply.

### Requirements and limits

- The Azure VM Agent must remain ready, with its required outbound HTTPS
  connectivity to Azure. The operator needs permission to invoke Azure VM
  Run Command on the host. This is not Arc Run Command and needs no inbound
  RDP/SSH port, Blob access, new storage resources or private endpoint.
- Run only one host Run Command operation at a time; do not overlap transfers
  with guest builds or other Run Command operations. Transfers are chunked
  and can take multiple calls; they are not intended for ISO/VHD/media.
- Executable inputs are allowlisted; credentials, installation media, operator
  settings and unrelated receipts are excluded. Bundles are limited to 5 MiB
  of source files and 3 MiB of base64 compressed payload. Receipts are limited
  to 1 MiB and read in chunks below Run Command's 4,096-byte output limit.
  Hashes check consistency, not author identity: trust still depends on the
  reviewed checkout, Azure authentication/RBAC and the host.
- Interrupted uploads can be retried. Authentication, VM Agent, malformed-output
  and integrity errors fail explicitly, never as a successful missing receipt.
  A ready bundle is pinned and not overwritten or reuploaded on every poll.
  Use `-RefreshHostStep` only when intentionally requesting fresh host execution
  (including using updated host scripts); selection changes also create a fresh
  request/folder. Old folders and results are not deleted.
- Keep the operator's ignored `.local` state, including
  `phase-two\run-command-transfer\<checkpoint>-run-command.json`, when resuming.
  Losing a publication pin requires sending a fresh bundle and rerunning host
  work. To switch between manual, Blob and Run Command, finish/accept pending
  work using its original method first; then select another method for the next
  checkpoint. Nothing automatically removes previously provisioned Blob storage
  or changes its networking/RBAC or charges.

## Optional authenticated Blob transfers

[Sync-DeploymentBundle.ps1](Sync-DeploymentBundle.ps1) replaces repetitive file
copying with versioned HTTPS uploads/downloads. Manual transfer remains the
default; `-UseBlobTransfer` is opt-in for local checkpoints 06, 07, 08 and 10.
It does not execute host work remotely or bypass approvals and device-code
sign-ins.

### One-time setup

1. Prepare checkpoint 06 normally and confirm participants. This creates the
   non-secret phase-two plan; an existing plan can also be used.
2. From the checkout on the PC/Cloud Shell, initialize storage:

   ```powershell
   .\Sync-DeploymentBundle.ps1 -Mode Initialize -Checkpoint 6
   ```

   Review the deterministic account name, Standard LRS storage/transaction/egress
   costs and container-scoped RBAC assignments. Type the printed `CREATE <name>`
   approval only if authorized. The account disables anonymous Blob access and
   shared-key authentication, requires HTTPS/TLS 1.2, and has `bundles` and
   `receipts` containers. This is authenticated public-endpoint storage, **not**
   a private endpoint. Account-name/ownership/configuration collisions fail.
   `Microsoft.Storage` must be available; policy and RBAC failures stop setup.
   Creating role assignments requires the appropriate Azure RBAC permissions.

   By default the same interactive Entra user is used on both machines.
   Optional `-OperatorPrincipalId` and `-HostPrincipalId` accept Entra **user
   object IDs** for separate accounts. The operator gets bundle contributor and
   receipt reader; the host user gets bundle reader and receipt contributor.
   A shared identity has the combined permissions. RBAC can take several minutes
   to propagate; retry after propagation, not with account keys or SAS tokens.
   Automatic operator discovery uses Microsoft Graph `/me` with the selected
   subscription's authentication context. If your tenant disallows this lookup,
   supply your approved Entra user object ID with `-OperatorPrincipalId`;
   lookup failures never provision resources or silently select another user.

3. Bootstrap an up-to-date checkout and Azure CLI **once on the host** through
   an approved method. The checkout supplies the transfer script and its shared
   helpers; downloads never execute code automatically. In an elevated host
   PowerShell console, sign in to the intended tenant:

   ```powershell
   az login --use-device-code --tenant <tenant-id>
   ```

   Cloud Shell uses your existing Azure sign-in. Both sides explicitly check
   the plan's subscription and tenant. Transfers deliberately use interactive
   identity, **not** the VM managed identity: checkpoint 06 blocks VM metadata
   access for Arc. No metadata/firewall exception is added.

### Each host checkpoint

On the PC/Cloud Shell:

```powershell
.\Start-Deployment.ps1 -Checkpoint 6 -UseBlobTransfer
```

The coordinator first checks for a receipt from the pinned publication. If
absent, it publishes the bundle and prints its exact manifest pin and host
download command. Copy that command through your trusted operator channel;
it contains only non-secret plan/version information. No refreshed plan file
needs to be copied separately. Run the command using the host's bootstrap
checkout, then run `host\Invoke-PhaseTwoHost.ps1` in the returned download folder.

Each download uses a fresh folder and does not overwrite existing results.
For checkpoint 07, supply `-PreviousBundlePath` pointing at the prior host
download with its completed checkpoint 06 receipt. Use the same option when
downloading a refreshed checkpoint 08 bundle to retain matching partial SQL/RHEL
progress. When a participant selection changes, start checkpoint 06 in a fresh
download without carrying old-selection receipts.

After host work, use the bootstrap transfer script:

```powershell
.\Sync-DeploymentBundle.ps1 -Mode Upload -Checkpoint 6 `
    -PlanPath 'F:\Build\<download-folder>\plan.json' `
    -StorageAccount <published-account>
```

Rerun the same local `Start-Deployment.ps1 -Checkpoint 6 -UseBlobTransfer`.
It downloads and validates the receipt before promoting it locally. Repeat for
checkpoint 07 and any applicable host workload/CPU checkpoint. Windows-only
checkpoint 08 is local/`NotApplicable`; checkpoint 09 always remains local.
Use `-ConfigurationPath` on the entry point, or `-ConfigPath` on the standalone
transfer script, if your defaults file is elsewhere.

Only allowlisted scripts and the validated non-secret plan are published.
Credentials, SQL/RHEL media, local operator settings and result folders are
never published with executable bundles. Bundle/request/participant revision,
manifest and receipt bindings are checked; a hash detects inconsistent content,
not the identity of its author. Trust depends on the approved source, Entra RBAC
and your trusted publication command. Failed, stale, malformed or wrong-request
receipts do not replace the last good local result. A failed/partial host receipt
can be uploaded to surface its error, but cannot complete the local checkpoint.
Normal authentication/network errors fail explicitly rather than being treated
as an absent receipt.

Storage persists and incurs charges until you explicitly clean it up. No
automatic teardown, lifecycle deletion, anonymous sharing, SAS generation or
credential storage is configured.

## Prerequisites and boundaries

- One operator at a time; no scripts are a distributed deployment lock.
- Selected guests installed, booted and reachable, with the sizing and static
  addresses from earlier checkpoints for every selected guest. No automatic start, rebuild or resize.
- Windows guest `labadmin` passwords for selected guests; RHEL `labadmin` SSH access and sudo when selected.
- When RHEL is selected, Windows OpenSSH Client (`ssh.exe` and `scp.exe`) available **on the host**.
  Install the optional capability through your approved Windows feature process
  if absent; these scripts do not change host features or restart it.
- Before accepting an SSH host key, compare its fingerprint with
  `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` at the RHEL console.
  No SSH trust checking is disabled. Authentication prompts may repeat.
- When RHEL is selected, authorized RHEL repositories/entitlements configured inside Linux before
  checkpoint 07 (agent dependencies, including Python if absent) and checkpoint
  08. Red Hat account details are not requested or copied by scripts.
- When SQL is selected, authorized SQL Server 2019 or newer **Enterprise Core** ISO on the host for checkpoint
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
builds, then discovers guests for a new plan or `-SelectGuests`. The host step checks all selected running VMs, CPU/RAM, generation, lifecycle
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

`ONBOARD` approves installation of missing Arc agents and connection of selected
machines. Windows MSI signatures must be valid Microsoft signatures. Selected Linux
downloads Microsoft's published installer over HTTPS. Existing registrations
must match the exact tenant/subscription/group/name/region; no disconnect,
reconnect or identity adoption is attempted automatically.

### Optional Windows service-principal authentication

Device-code sign-in remains the default. For a Windows-only selection, run the
interactive host step from the current bundle with:

```powershell
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 7 -UseServicePrincipal
```

After `ONBOARD`, enter the Application (client) ID of a customer-approved Entra
app registration and its client secret **value**, not the Secret ID. The app
needs **Azure Connected Machine Onboarding** scoped to the destination resource
group, in the plan's tenant. A separately created managed identity is not this
credential. The option changes only agent onboarding authentication: the
operator still authenticates to Azure separately, and existing Windows
administrator credentials are used for PowerShell Direct.

The host prompts once and sends the credential object only to Windows Arc
actions over PowerShell Direct. The secret is not added to plans, receipts,
transfer packets or process arguments. Each target creates an empty temporary
config, restricts access to the executing Windows identity and SYSTEM before
writing credentials, and removes it in `finally`. Service-principal connection
output is not streamed; failures are explicit and never fall back to device
code. The in-memory host secret is disposed even if receipt writing fails.
Existing registration scope checks, MSI signature checks and checkpoint-6
metadata protections are unchanged.
Forced process/VM termination can prevent temporary-file cleanup; avoid it
during authentication and have an administrator remove any residual
`ArcOnboarding-*.json` from the executing account's temp folder if that occurs.

This host-only option is restricted to checkpoint 07, Windows participants and
client secrets. It rejects RHEL selections explicitly; it does not change the
existing Linux/device-code flow or provide certificate authentication.

For an already published/pinned Run Command bundle, update the checkout and
prepare a new request on the operator side:

```powershell
.\Start-Deployment.ps1 -Checkpoint 7 -UseRunCommandTransfer -SkipArcProbe -RefreshHostStep
```

Run the host command above from the **newly printed** bundle folder, then collect
the result with the same operator command **without `-RefreshHostStep`**.
The refresh preserves checkpoint 06 but invalidates later acceptance.
With manual/Blob transfers, likewise prepare and transfer the fresh bundle
using that method. No credential is supplied to the Cloud Shell entry point.

Use the customer's approved identity and credential policies; this method does
not disable Conditional Access or change RBAC automatically. Microsoft documents
the [authentication methods](https://learn.microsoft.com/en-us/azure/azure-arc/servers/azcmagent-authentication)
and [service-principal onboarding](https://learn.microsoft.com/en-us/azure/azure-arc/servers/onboard-service-principal).

### Resource regions and verification

The host and selected non-SQL guests use the configured primary region. New SQL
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
have their own regional prerequisites and are not enabled by checkpoints 06-10.

After importing the receipt, the PC verifies the selected Connected Azure resources,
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

This still requires a valid host onboarding receipt and verifies all selected machines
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

### Optional CPU-only mode (no SQL/RHEL installation)

To demonstrate contention without SQL or RHEL media, build/select all four
Windows guests at checkpoint 06, including `SQL2019-GUEST`, and complete 06-07.
Leave RHEL unselected. Run on the operator PC/Cloud Shell:

```powershell
.\Start-Deployment.ps1 -Checkpoint 8 -WorkloadMode CpuOnly
```

This explicitly records application workloads as `Skipped` and completes
locally: no host workload command, SQL ISO, SQL engine, SQL collectors or RHEL
installation is required. The SQL-named VM remains a real Windows participant,
not a verified SQL server. Checkpoint 09 still requires fresh OS telemetry for
every selected machine and Hyper-V scheduling counters, but omits SQL DCRs,
application tables, workload panels and application-stream acceptance.

`-WorkloadMode` applies only at checkpoint 08; the choice persists in the plan
and transferred bundles. Plans without a mode retain existing `Full` behavior.
To restore actual workload installation, run checkpoint 08 with
`-WorkloadMode Full` and complete its host step. Changing modes creates a fresh
checkpoint-08 request and invalidates later monitoring/load and alert acceptance.
Rerun checkpoint 09 before 10, and reconcile checkpoint 11 if configured.
Existing agents, application installations, DCR associations, tables and alerts
are not deleted or disabled and may continue incurring charges.

### Full workload installation (default)

On the host, `WORKLOADS` approves SQL disks, installation/license terms and
collectors, including `Log on as a batch job` for `SQL2019-GUEST\HvSqlCollector`
only, plus RHEL packages/services. SQL data/log VHDXs are dynamic 64/32 GiB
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
authentication). Existing engines must be SQL Server 2019 or newer and match the selected edition
(Enterprise Core by default, Developer only when explicitly selected).
Setup is Microsoft-signature-checked and accepts product major versions 15+
(including SQL Server 2022/16.x and 2025/17.x), with a warning for newer media.
The product version is checked, not the differently formatted file version.
SQL Server 2025 Enterprise Developer and Standard Developer editions are accepted
with `-SqlEdition Developer`. The `SQL2019-GUEST` name and legacy script names
remain unchanged; they do not restrict the engine to SQL Server 2019.
After updating scripts, use operator checkpoint 8 with `-RefreshHostStep` to
generate a fresh bundle, run from its newly printed host folder, and collect
the receipt without refreshing again.
A requested restart blocks completion
until you perform a planned **guest-only** restart and rerun. No automatic
restart is performed. The existing SQL collector installer creates its
least-privilege collector account, demo databases and scheduled task; enter the
**same account password on reruns**. It sets the SQL memory ceiling to 80% of
guest RAM after a headroom check and verifies fresh JSON output.
Before registering/starting the collector task, checkpoint 08 ensures
`SeBatchLogonRight` for the enabled local `HvSqlCollector` account by SID.
This is idempotent and preserves all other account rights, existing policy
entries and passwords. It does not grant administrator membership or remove
deny policies. Failure to grant the right stops setup explicitly; organization
policy can still override the local grant and prevent task startup.
The continuous collector task allows battery power, does not stop on a power
transition, and starts when available. Verification waits up to two minutes for
a Running task and a newly written, parseable JSON row; old log files do not
count. Failure reports the task state, hexadecimal LastTaskResult and collector
errors. `0x00041303` means the task has not run, not that SQL must be reinstalled.
If task History reports `0x80070569` (Win32 1385), the account lacks the required
logon type. Checkpoint 08 now grants the local allow right automatically.
For a separate repair with authorization to change local user rights, run
[Grant-SqlCollectorBatchLogon.ps1](host/Grant-SqlCollectorBatchLogon.ps1) from
the checkout on the host, or copy it and [guest-sql.ps1](assets/guest-sql.ps1)
into the same host folder, then run in elevated PowerShell:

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

Every selected workload must pass with the same bundle/request before local acceptance.
With only SQL or only RHEL selected, the other workload is not required.
With neither selected, local checkpoint 08 records `NotApplicable`. A failed
other workload does not erase the successful part's timestamp.

## 09: enable and validate monitoring

Run on the PC:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 9
```

`MONITOR` approves AMA and applicable prefixed DCRs/associations, with custom-table
schemas and SQL-memory/Linux-disk panels only for selected workloads. The original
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
Heartbeat and Perf on every selected exact Arc resource ID, host Hyper-V dispatch-wait
counters, and SQL performance/custom-table or Linux-disk rows only when selected.
Queries do not reference absent custom tables in a Windows-only demo.
Query errors fail explicitly; missing data times out with a Failed state, not
Completed. Fix the issue and rerun checkpoint 09. It does not backfill old data.
Ingestion and retention incur Azure charges.

For hands-on workspace queries and a customer demonstration sequence, see the
[Log Analytics KQL exploration guide](LOG-ANALYTICS-KQL.md). It covers the existing
tables and explains the distinction between infrastructure telemetry and the
checkpoint-10 SQL latency samples, which are not ingested into the workspace.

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
if collection appears broken. The scene requires E8 configuration and eight actual host logical processors.
In default `Full` mode it requires all four Windows guests and the installed SQL
workload. RHEL is optional; if selected, its workload must also be installed and
is checked before and after the scene. Windows-only Full mode preserves the
existing SQL monitoring; there is no need to switch workload modes or repeat
checkpoints 08-09 solely to omit RHEL. In `CpuOnly` mode, selected at checkpoint 08, it requires
`WIN2019-GUEST`, `WIN2022-GUEST`, `WIN2025-GUEST-01` and `SQL2019-GUEST`, with no
RHEL or SQL engine/media. SQL2019-GUEST is checked as a reachable passive Windows
observer before and after the load, not as a running SQL service.
Smaller demos can stop at checkpoint 09;
checkpoint 10 reports its missing prerequisites. D16 is refused:
12 busy guest vCPUs do not oversubscribe 16 host vCPUs; there is no automatic
resize or more aggressive load.

`LOAD` approves 30-900 seconds of four bounded workers on each of the three
Windows neighbours. In Full mode, SQL stays running and, when selected,
RHEL nginx/observers are checked before and after; CPU-only mode makes no application-health or
SQL-query/Linux-HTTP-latency claim. Only recorded worker PIDs with matching creation times are
cleaned up. Each worker also self-expires if the console is interrupted.
Cleanup errors are reported, not converted into success.

Copy the result back and rerun local checkpoint 10 to save its observation
window. Completion means the bounded scene ran and cleanup checks passed,
**not** that a particular CPU-wait or response-time threshold was achieved.
Compare the recorded UTC window with a quiet baseline in the workbook.

### Opt-in measured SQL latency (Full only)

Prepare a fresh request locally (add your normal transfer switch, such as
`-UseRunCommandTransfer`, if used), then copy/download the printed bundle:

```powershell
.\Start-Deployment.ps1 -Checkpoint 10 -RefreshHostStep
```

Use that **refreshed checkpoint-10 bundle** on the E8 host:

```powershell
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 10 -Seconds 60 -MeasureSqlLatency
```

This switch is rejected outside host checkpoint 10 and in `CpuOnly`. It uses
the existing `labadmin` PowerShell Direct session and integrated SQL authentication
in the existing `OrdersDemo` database; no installation, grants, passwords or
collector settings are changed. The default scene is unchanged when omitted.
Approve `LOAD`; credential prompts are never timed as query contention.

Two warm-up queries are excluded, then a quiet baseline is sampled before load.
Contention samples start only after all twelve neighbouring workers have been
started and their exact identities verified. Sampling stops within their
conservative remaining load window; recovery starts after worker cleanup.
The same open connection and fixed read-only synthetic query hash 100,000
generated integers with `MAXDOP 1` in every phase. This is a synthetic CPU
benchmark, not customer-query performance. No customer data is read or modified,
and there are no huge joins or fabricated waits. Each phase collects at most 20 queries,
baseline/recovery have a 10-second sampling budget, and each query has a timeout
of at most 5 seconds (shortened near the phase deadline). SQL failures/timeouts,
missing samples and cleanup failures fail the checkpoint explicitly.

Actual guest-measured milliseconds and UTC timestamps stream to the console.
`results\10.json` includes `sqlLatency.samples`, errors, warm-up count and
per-phase counts, mean/median/nearest-rank p95, plus median comparisons. Reuse
the normal receipt copy, Blob Upload or Run Command collection; there is no
extra result file, workbook or DCR. A material increase is reported only when
the contention median exceeds baseline by **both** 1 ms and 10%; otherwise the
output says **No material increase observed**. A numeric slowdown is not required
for completion and is never guaranteed. Compare recovery as well as contention.

## 11: optional alerts and email

After local checkpoint 09 is Completed for the same bundle, run **on your PC**:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 11
```

No host bundle copy or rerun of the CPU scene is required for configuration.
The [alerts checkpoint](checkpoints/11-Alerts.ps1) reuses the repository's
three selected [alert payloads](assets/alerts/), preserving their
operational lookbacks, severity and automatic resolution settings:

- **Host CPU:** average hypervisor logical-processor `_Total` utilization
  greater than 80% over a 10-minute lookback.
- **Per-guest scheduling wait:** P95 virtual-processor dispatch wait over
  five minutes, split by guest, above the calibrated threshold in nanoseconds.
- **Missing heartbeat:** more than ten minutes since the last heartbeat for
  any selected exact Arc resource ID. The query searches one day back and
  treats a machine with no heartbeat in that window as missing.

All three evaluate every five minutes and use the exact lab workspace.
They are lab starting points, not a production policy or a guarantee that
every individual sample continuously exceeded a threshold.

### First-run calibration and approval

1. Stop the CPU scene and leave the lab quiet for at least 15 minutes.
2. Enter **one email address** you are authorized to notify.
3. Type `CALIBRATE` to confirm that the window is quiet. The script queries
   the last 15 minutes through the Log Analytics REST API. It requires fresh
   scheduling-wait coverage for all selected guests over at least 12 minutes and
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
are not overwritten except for an explicitly approved participant-selection
reconciliation verified against the saved prior definitions.
If creation partially succeeds, rerun checkpoint 11: approved settings are
retained and only missing resources are created. An interrupted approved
selection reconciliation retains both old and new definitions for safe retries.
No rollback deletes resources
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
only. Scope/bundle/request identity, participant revision, exact selected machine coverage, Completed status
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
