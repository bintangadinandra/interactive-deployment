# Quick setup: start small, add guests later

The shortest supported demo path is **the host plus one Windows guest**.
You can start with two guests instead, or add more after the first demo works.
You do not need SQL, RHEL, a CPU load scene or alerts to demonstrate Arc and
monitoring.

```text
1 -> 2 -> 3 -> 4 (one or two guests) -> skip 5 -> 6 -> 7 -> 8 -> 9
                                                               |
                                               optional: 10 and/or 11
```

This guide uses Run Command transfers and skips the optional Arc execution
probes. It does not change script defaults or bypass other verification.
Installing Arc on the outer Azure host VM is **lab evaluation only**, not a
supported production deployment pattern.

## Before starting

- Use **Cloud Shell PowerShell** and an up-to-date checkout containing `assets`.
  Run the Cloud Shell commands below from the folder containing
  [Start-Deployment.ps1](Start-Deployment.ps1).
- **Cloud Shell** means your operator session. **Host PowerShell** means an
  elevated Windows PowerShell console inside the host, reached through Bastion.
- Azure CLI and Bicep must be available. If Bicep is missing, run
  `az bicep install`. Cloud Shell normally supplies Azure sign-in; use `az login`
  if your operator session is not signed in.
- Check the Arc CLI extension in **each fresh Cloud Shell session**; do not
  assume an earlier session's installation is still available.
  **Cloud Shell:**

  ```powershell
  az extension show --name connectedmachine --query version -o tsv
  ```

  If it reports that the extension is not installed, install it before continuing:

  ```powershell
  az extension add --name connectedmachine
  ```

- Have the required deployment, VM Run Command, Arc, extension, tagging and
  Log Analytics query permissions. Required providers must already be registered:
  `Microsoft.Network`, `Microsoft.OperationalInsights`, `Microsoft.Compute`,
  `Microsoft.HybridCompute`, `Microsoft.GuestConfiguration`,
  `Microsoft.HybridConnectivity` and `Microsoft.Insights`.
- Use an available supported host size with sufficient family and regional
  quota: `Standard_E8s_v6`, `Standard_E8s_v7` or `Standard_D16s_v6`.
  All have 64 GiB RAM. Choose an E8 host if you intend to run the original
  optional CPU-contention scene or its CPU-only alternative later.
- **Preserve your state.** Keep [deployment.json](deployment.json) and the
  checkout's hidden `.local` folder in approved persistent storage, or back
  them up before ending the session. Do not assume a temporary Cloud Shell
  checkout will survive a new session. Do not commit `.local` or credentials.
- Bastion, NAT, public IPs, the VM, disks and monitoring incur charges. There is
  no automatic teardown. Stopping the VM does not stop every resource's charges.

Use single-dash PowerShell parameters: `-Checkpoint`, not `--Checkpoint`.
Saved settings appear in brackets; press Enter to reuse them. Keep the same
subscription, resource group, prefix and region when continuing a deployment.
For another defaults file, add `-ConfigurationPath <path>` to each entry command.

Run **one operation at a time** against the host. Wait for a guest build or
checkpoint operation to finish before starting another.

## 1. Deploy the foundation

**Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 1
```

Enter the subscription, resource group, Azure region code and resource prefix.
The prefix is 1-8 lowercase letters/digits, starting with a letter.

If needed, approve resource-group creation with `CREATE`. Review what-if and
type `DEPLOY` only when satisfied. Continue after checkpoint 1 completes.

## 2. Provision the host

**Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 2
```

Reuse your saved settings and choose a supported host size with available quota.
For a new host, approve `PREVIEW`, enter and securely save the host password,
review what-if, then approve `DEPLOY`.

After completion, open the host VM in Azure Portal, select **Connect > Bastion**,
and verify that you can sign in as `labadmin`. Keep passwords out of transcripts,
recordings and shared logs.

## 3. Prepare Hyper-V

**Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 3
```

For the initial build:

1. Review and approve `PREPARE` for the data disk and Hyper-V installation.
   The `F:` drive is created **inside the host VM**, not in Cloud Shell.
2. Approve `RESTART` when ready. Bastion will disconnect.
3. After the host restarts and its Azure VM Agent is ready, rerun the same
   checkpoint 3 command.
4. Approve `CONFIGURE` when prompted and wait for completion.

Keep the Azure VM Agent enabled; guest builds and bundle transfers use it.

## 4. Build only the Windows guests you need now

Start with **one** guest. **Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 4 -GuestName WIN2022-GUEST
```

Review the evaluation terms, approve `BUILD`, and enter a separate guest
`labadmin` password. Save it securely; later host steps need it.

Wait until that guest is verified successfully. No guest build commands need
to be pasted into the host. To resume an interrupted build, rerun the same
checkpoint 4 command with the **same `-GuestName`**.

**You can continue to checkpoint 6 with just this guest.**

For a two-guest demo, build the second guest after the first finishes.
**Cloud Shell, optional:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 4 -GuestName WIN2025-GUEST-01
```

`WIN2019-GUEST` is also supported. Use whichever one or two Windows guests suit
your demo; you do not need to build all of them. `SQL2019-GUEST` is an optional
workload guest, not required for this Windows-only path.

### Optional SQL guest and installation media

**Cloud Shell, optional:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 4 -GuestName SQL2019-GUEST
```

This builds the **Windows guest**, not the SQL Server engine. For a first SQL
installation, obtain a SQL Server 2019 or newer ISO **before checkpoint 8**, not before
checkpoint 4. Download or copy it separately onto the **host VM**, for example
under `F:\ISO`; the script bundle transfer does not transfer installation ISOs.

The default requires authorized **Enterprise Core** media. For a non-production
Developer lab, use Microsoft's SQL Server downloader, choose
**Download Media > ISO**, and use `-SqlEdition Developer` on the host at
checkpoint 8. Evaluation media are not supported. See the
[SQL media download and edition instructions](PHASE-TWO.md#08-configure-workloads).
An already-installed matching SQL engine does not require the ISO again.
SQL Server 2022 and 2025 media are also accepted; the guest remains named
`SQL2019-GUEST`. For 2025, Enterprise Developer and Standard Developer editions
both use `-SqlEdition Developer`.

**For the CPU-only alternative, build this Windows guest but skip SQL media
and installation entirely.** Choose `-WorkloadMode CpuOnly` at checkpoint 8
below; `SQL2019-GUEST` then represents a passive Windows observer, not a
verified SQL server.

## 5. Optional: install RHEL

**Skip this section for the fastest Windows-only path.** To include
`RHEL94-GUEST`, finish any active Windows builds, then:

1. Obtain the authorized **RHEL 9.4 x86_64 Binary DVD**, not the Boot ISO.
   Verify Red Hat's published checksum and stage it on the **host VM** at:

   ```text
   F:\ISO\rhel-9.4-x86_64-dvd.iso
   ```

   Download/copy the ISO separately; Run Command bundle transfers do not move
   installation media. Have at least 150 GiB free disk and 12 GiB free RAM
   on the host for preparation.

2. **Cloud Shell:**

   ```powershell
   .\Start-Deployment.ps1 -Checkpoint 5
   ```

   Review and approve `CREATE`. This prepares the VM and boots its installer;
   it does **not** install Linux automatically. `AwaitingInstallation` is the
   expected checkpoint 5 state.

3. Connect to the host through **Bastion**, then open
   **Hyper-V Manager > RHEL94-GUEST > Connect**.
   Install RHEL 9.4 **Server** on its intended blank 127-GiB disk.
   Keep root login disabled and create `labadmin` with administrator/wheel
   membership and a private password.

4. Configure the guest:
   - Hostname: `RHEL94-GUEST`
   - Address: `192.168.100.14/24`
   - Gateway: `192.168.100.1`
   - DNS: `8.8.8.8,1.1.1.1`
   - Time zone: `Asia/Bangkok`
   - SELinux: **Enforcing**

5. After installation, eject the DVD in Hyper-V settings and reboot the
   **guest**, not the host. Ensure the host has OpenSSH Client (`ssh.exe` and
   `scp.exe`). Verify the guest's SSH host-key fingerprint through its console
   before accepting it. **Host PowerShell:**

   ```powershell
   ssh -l labadmin 192.168.100.14
   ```

6. Confirm the OS, hostname, network, sudo access and enforcing SELinux.
   Configure authorized Red Hat repositories/entitlements inside RHEL before
   checkpoints 7-8; nginx and collectors are installed at checkpoint 8.

Continue to checkpoint 6 once Linux is installed and reachable. Do not wait
for checkpoint 5 alone to certify the OS: later host verification does that.
For detailed checks and reruns, see the
[guided RHEL installation](README.md#checkpoint-05-guided-rhel-installation) and
[SSH/repository prerequisites](PHASE-TWO.md#prerequisites-and-boundaries).

## 6. Select participants and prepare Arc

**Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 6 -SelectGuests -UseRunCommandTransfer
```

Select only installed, running guests. For example:

```text
WIN2022-GUEST
```

Or, if both guests are ready:

```text
WIN2022-GUEST,WIN2025-GUEST-01
```

If you also installed RHEL or built the SQL guest, include `RHEL94-GUEST`
and/or `SQL2019-GUEST` in the same selection. Select only guests whose OS
installation has finished.

The host is included automatically. Confirm the selection with `SELECT`.
The script sends the bundle to the host and prints its exact folder and commands.
An `AwaitingHost` state is expected at this point, not a failure.

**Host PowerShell:** use the printed folder, then run:

```powershell
Set-Location '<printed-host-bundle-folder>'
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 6
```

Supply selected guest credentials when prompted. Review and approve `PREPARE`
for Arc metadata protection. Leave the resulting receipt in that folder.

**Cloud Shell:** collect and verify the receipt:

```powershell
.\Start-Deployment.ps1 -Checkpoint 6 -UseRunCommandTransfer
```

No manual file copy, Blob setup or host upload command is needed. You do not
need `-SelectGuests` again merely to collect the receipt.

## 7. Onboard Arc without the optional execution probes

First, confirm the extension check above succeeded and run this **read-only
Cloud Shell check** before starting checkpoint 7:

```powershell
$config = Get-Content .\deployment.json -Raw | ConvertFrom-Json
az connectedmachine list `
  --subscription $config.subscriptionId `
  --resource-group $config.resourceGroup `
  --query "[].{Name:name,Status:status,Location:location}" `
  --output table
```

Use your actual configuration-file path if it is not `deployment.json`.
An empty list is expected if nothing has been onboarded yet. For an existing
deployment, the table shows registrations without the large public-key columns.
If this command hangs or fails, resolve the CLI/API issue before running the
checkpoint; `-SkipArcProbe` does not bypass this machine-list request.

### Recommended: service-principal sign-in (Windows-only)

For the Windows-only demo, customer IT can approve an **App registration**
with **Azure Connected Machine Onboarding** on the lab resource group and a
valid client secret. This is not a user-assigned managed identity. Cloud Shell
still uses your operator account; Windows guest administrator passwords are
still needed for PowerShell Direct.

After updating the checkout, **Cloud Shell:** prepare a fresh checkpoint-7
bundle so an earlier completed receipt or pinned upload is not reused:

```powershell
.\Start-Deployment.ps1 -Checkpoint 7 -UseRunCommandTransfer -SkipArcProbe -RefreshHostStep
```

This retains checkpoint 6 but invalidates later acceptance. Use the **newly
printed host folder**, not a bundle from an earlier upload.

**Host PowerShell:**

```powershell
Set-Location '<newly-printed-checkpoint-7-bundle-folder>'
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 7 -UseServicePrincipal
```

Approve `ONBOARD`, then enter the **Application (client) ID** and **client
secret value**, not its Secret ID. The secret prompt is secure; it is reused
for this run's selected Windows participants. The tenant comes from the plan.
No browser/device code is used for new service-principal connections, and an
authentication failure does not fall back to device-code login.

The secret is not saved in configuration defaults, bundles or receipts, or
passed as a plaintext command-line argument. Each machine briefly uses an
access-restricted temporary agent configuration file, deleted afterward even
on authentication failure. Agent connection output is suppressed in this mode
to avoid exposing credentials. Existing matching registrations are still
verified without reconnection; checkpoint-6 protections remain unchanged.
Avoid forcibly terminating the shell or VM during authentication; doing so
can prevent temporary-file cleanup.

`-UseServicePrincipal` applies **only to the host checkpoint-7 command**, not
the Cloud Shell entry point. This first option supports Windows participants
and client secrets only. A selection containing RHEL is explicitly rejected;
use the alternative device-code flow below for selections containing RHEL.

For a one-guest re-onboarding test, remove its extensions before disconnecting.
If you deleted its Arc resource in the portal, clear the local Arc registration
inside that guest with `azcmagent disconnect --force-local-only` before the test.
Do not delete the Hyper-V VM or uninstall its OS. See Microsoft's
[disconnect instructions](https://learn.microsoft.com/en-us/azure/azure-arc/servers/uninstall-agent)
and [service-principal onboarding requirements](https://learn.microsoft.com/en-us/azure/azure-arc/servers/onboard-service-principal).

### Alternative: device-code sign-in

Use this branch **instead** if customer policy permits device-code sign-in,
or your selection includes RHEL. The script still defaults to device-code
sign-in when `-UseServicePrincipal` is omitted.

**Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 7 -UseRunCommandTransfer -SkipArcProbe
```

**Host PowerShell:** switch to the **new folder printed for checkpoint 7**:

```powershell
Set-Location '<printed-checkpoint-7-bundle-folder>'
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 7
```

Approve `ONBOARD` and complete the credential/device-code sign-ins as prompted.
Matching existing Arc registrations are verified rather than disconnected
and reinstalled.

### Collect the receipt (either authentication method)

**Cloud Shell:** collect the receipt and finish verification:

```powershell
.\Start-Deployment.ps1 -Checkpoint 7 -UseRunCommandTransfer -SkipArcProbe
```

For either authentication method, do **not** repeat `-RefreshHostStep` when
collecting the completed receipt. Continue through checkpoints 8-9 after
acceptance, using `-WorkloadMode CpuOnly` at 8 if SQL installation is not wanted.

Use `-SkipArcProbe` on **both** Cloud Shell invocations. It skips only the
optional Arc Run Command create/execute/delete checks, not registration checks
or monitoring validation. Probe verification is recorded as `Skipped`, not
`Verified`. It does not cancel an already-running probe.

The transfer still uses **Azure VM Run Command**, which is separate from the
optional **Arc Run Command** probes.

## 8. Record or install workloads

### CPU-only demo, without SQL installation or RHEL

For contention, select all four Windows guests at checkpoint 6:
`WIN2019-GUEST,WIN2022-GUEST,WIN2025-GUEST-01,SQL2019-GUEST`.
Leave RHEL unselected and complete checkpoints 6-7 normally.

**Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 8 -WorkloadMode CpuOnly
```

This completes locally with workloads explicitly marked `Skipped`. No ISO,
SQL engine, SQL collectors, RHEL packages or host checkpoint-8 command is needed.
The mode is saved; normal retries do not need the option again.

Run checkpoint 9 next. It still verifies fresh OS Heartbeat/Perf and host
scheduling-wait data for the host and all four guests, but does not deploy or
require SQL/Linux application telemetry. The SQL-named VM is just a Windows
observer. After monitoring completes, continue to checkpoint 10.

### Windows-only, without SQL or RHEL

**Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 8
```

With only Windows guests and no `SQL2019-GUEST` or `RHEL94-GUEST` selected,
this completes locally with workloads marked `NotApplicable`.

**Do run checkpoint 8.** Checkpoint 9 requires its completed state, even though
there is no host workload installation for this demo.

### If SQL or RHEL is selected

Use this branch for **real application installation**, not the CPU-only mode.
Ensure the SQL ISO
is on the host for a first SQL installation and RHEL repositories are configured
when RHEL is selected.

**Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 8 -UseRunCommandTransfer
```

If you previously selected CPU-only mode, add `-WorkloadMode Full` to this
Cloud Shell command to restore real workload installation. A mode change
invalidates later monitoring/load acceptance: finish checkpoint 8, then rerun 9
before 10. Existing agents, collectors and Azure resources are not removed.

**Host PowerShell:** use the newly printed folder:

```powershell
Set-Location '<printed-checkpoint-8-bundle-folder>'
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 8
```

For **Developer** SQL media, replace the host invocation with:

```powershell
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 8 -SqlEdition Developer
```

Keep that edition option on SQL reruns. Review and approve `WORKLOADS`.
For a first SQL installation, enter the actual **host ISO path** when prompted.
Save the collector password securely and reuse the same password on reruns.
The SQL host step also ensures `Log on as a batch job` for the local
`HvSqlCollector` account before starting its task. `WORKLOADS` approves this
targeted grant; existing rights, passwords and deny policies are preserved.
Organization policy can still prevent the task from running.
Only selected workloads are required; RHEL-only does not need SQL media.

If SQL setup requests a reboot, perform the planned **guest-only** reboot and
rerun the host step. After host completion, **Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 8 -UseRunCommandTransfer
```

Continue to checkpoint 9 after receipt verification completes.

## 9. Enable monitoring and finish the small demo

**Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 9
```

Review and approve `MONITOR`. The script configures the Azure Monitor Agent,
data collection and a workbook for the selected machines, then verifies fresh
telemetry. Agent provisioning and ingestion still need to complete; do not
start a second checkpoint while waiting.

After success:

- In **Azure Arc > Machines**, confirm the host and selected guests are Connected.
- Check that their Azure Monitor Agent extensions succeeded.
- Open the generated workbook and inspect host/guest CPU and guest scheduling
  wait. The script's final checks require fresh Heartbeat and Perf data.

**The main demo is complete here.** SQL, Linux, load generation and email are
not prerequisites.

## Add another guest later

Finish any active operation first. You do not need to rebuild the host or repeat
checkpoints 1-3 simply to add a guest.

1. **Cloud Shell:** build the additional guest, for example:

   ```powershell
   .\Start-Deployment.ps1 -Checkpoint 4 -GuestName WIN2025-GUEST-01
   ```

2. After it completes, **Cloud Shell:**

   ```powershell
   .\Start-Deployment.ps1 -Checkpoint 6 -SelectGuests -UseRunCommandTransfer
   ```

3. Select **all guests you want to keep monitoring, including the new guest**.
   For example, `WIN2022-GUEST,WIN2025-GUEST-01`. If you started with Windows
   2019 and added Windows 2022, select `WIN2019-GUEST,WIN2022-GUEST`.
4. Repeat the host/Cloud Shell checkpoint 6 exchange, then checkpoints 7-9 above.
   Keep `-SkipArcProbe` on checkpoint 7. Use each checkpoint's newly printed
   host folder, not an earlier bundle.
5. If alerts were configured, rerun checkpoint 11 after monitoring to reconcile
   the expanded selection.

Changing the selection invalidates later local acceptance; it does not rebuild
matching guests or reinstall matching Arc agents. Do not select only the new
guest unless you intentionally want to exclude earlier guests from this demo.

To add real SQL or RHEL workloads instead, follow the full
[workload prerequisites and flow](PHASE-TWO.md#prerequisites-and-boundaries).
Use checkpoint 8 `-WorkloadMode Full` if you previously chose CPU-only mode.
Checkpoint 8 will then require the selected workloads rather than `NotApplicable`.

## 10. Optional CPU-contention scene

**One or two guests are not enough for this scene.** Both modes require verified
monitoring and an E8 host with eight actual logical processors. D16 is refused.

- **CPU-only:** build all four Windows guests using checkpoint 4, select
  `WIN2019-GUEST,WIN2022-GUEST,WIN2025-GUEST-01,SQL2019-GUEST` at checkpoint 6,
  complete checkpoint 7, choose `-WorkloadMode CpuOnly` at checkpoint 8, then
  complete checkpoint 9. **No RHEL or SQL ISO/installation is required.**
- **Full (existing default):** select all four Windows guests and complete
  actual SQL workload installation at checkpoint 8 and monitoring at 9.
  RHEL is optional; if selected, complete its workload and monitoring too.
  Windows-only Full mode retains SQL telemetry and checks SQL is running
  before and after the scene. No switch to `CpuOnly` is needed.

In either mode, WIN2019, WIN2022 and WIN2025 run four bounded workers each:
12 competing guest vCPUs on 8 host processors. By default, `SQL2019-GUEST` receives no
artificial load. In CPU-only mode it is a passive Windows observer, so this
demonstrates CPU/scheduling contention, **not SQL query or Linux HTTP latency**.

Once those prerequisites are met, **Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 10 -UseRunCommandTransfer
```

**Host PowerShell:** use the newly printed folder:

```powershell
Set-Location '<printed-checkpoint-10-bundle-folder>'
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 10 -Seconds 60
```

Review and approve `LOAD`. After host completion, **Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 10 -UseRunCommandTransfer
```

**Optional Full-only SQL benchmark:** prepare an updated bundle in **Cloud Shell**:

```powershell
.\Start-Deployment.ps1 -Checkpoint 10 -RefreshHostStep -UseRunCommandTransfer
```

Then, in the newly printed folder on the **host**, instead of the default command:

```powershell
.\host\Invoke-PhaseTwoHost.ps1 -Checkpoint 10 -Seconds 60 -MeasureSqlLatency
```

Uses existing `labadmin` integrated authentication and `OrdersDemo`; no SQL setup
or monitoring changes. Two warm-ups are excluded, followed by quiet baseline,
samples during verified neighbouring CPU load, then recovery after cleanup.
The same connection runs a read-only synthetic 100,000-integer hash query with
`MAXDOP 1`: at most 20 queries per phase, 10-second baseline/recovery budgets,
and at most 5 seconds per query. Prompts are not query timing. Live actual
milliseconds, UTC samples and mean/median/p95 are also saved in `results\10.json`;
collect it with the same Cloud Shell command above. No new workbook/DCR.
This is not customer-query performance and does not guarantee slowdown:
**No material increase observed** is valid; timeouts/errors fail explicitly.
The switch is rejected in `CpuOnly` and outside host checkpoint 10.

This proves bounded execution and cleanup, not that any particular contention
or alert threshold was reached. See the [full CPU-scene requirements](PHASE-TWO.md#10-optional-bounded-contention-demonstration).

## 11. Optional alerts and email

This can follow checkpoint 9 directly. **Checkpoint 10 is not required.**

**Cloud Shell:**

```powershell
.\Start-Deployment.ps1 -Checkpoint 11
```

Leave the lab quiet for the required baseline, enter one approved email address,
and follow the `CALIBRATE` and `ALERTS` approvals. No host command or bundle
transfer is needed. Alert configuration is separate from proving notification
delivery or an alert firing.

See [alert calibration, costs and verification](PHASE-TWO.md#11-optional-alerts-and-email).

## Pause, resume and common blockers

- Pause after a Cloud Shell checkpoint reports completion. An `AwaitingHost`
  checkpoint still needs its host work and receipt collection.
- Preserve `deployment.json` and the complete hidden `.local` folder. Azure
  resources alone do not restore lost bundle/request IDs, receipts or transfer
  pins. Restore your saved state before treating a new session as a resume.
- Rerun the same checkpoint and options after an interruption. For checkpoint
  4, retain the guest name; for checkpoint 7, retain `-SkipArcProbe`.
- Do not use `-RefreshHostStep` for a normal retry. It requests fresh execution
  and invalidates later acceptance. Stale receipts require fresh verification;
  never edit receipts or local state to make a checkpoint pass.
- If checkpoint 7 stops at `Reading selected Arc registrations`, it is waiting
  for `az connectedmachine list`, not an Arc execution probe. Check the
  extension and run the [read-only CLI check in step 7](#7-onboard-arc-without-the-optional-execution-probes)
  directly in **Cloud Shell** before retrying.
- If the host is stopped, deliberately start it and wait for Azure VM Agent
  readiness before resuming; these checkpoints do not automatically start it.
- If a resource/configuration check fails, inspect the reported field. Do not
  delete/recreate resources or change disk types just to retry.

Manual and [authenticated Blob transfers](PHASE-TWO.md#optional-authenticated-blob-transfers)
remain alternatives. This guide chooses
[Run Command transfers](PHASE-TWO.md#optional-run-command-transfers) to avoid
extra storage setup. Do not combine transfer switches or switch methods while
a checkpoint exchange is pending.
