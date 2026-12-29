# Interactive deployment

For the shortest path with one or two Windows guests, start with the
[quick demo setup](QUICKSTART-DEMO.md). It covers checkpoints 1-9, adding guests
later, and optional CPU/alert branches.
For Windows-only Arc onboarding, [step 7](QUICKSTART-DEMO.md#7-onboard-arc-without-the-optional-execution-probes)
presents service-principal sign-in first, with device-code sign-in as an alternative.

Checkpoint 01 builds the Azure foundation. Checkpoint 02 provisions the private
Windows host VM. Checkpoint 03 prepares its data disk, installs Hyper-V and
configures the internal guest network. Checkpoint 04 builds and verifies the
four nested Windows guests, one per run. Checkpoint 05 prepares the RHEL VM
and guides manual OS installation; it does not verify Linux completion.
Checkpoints 06-10 add a hybrid operator-PC/host workflow for Arc prerequisites,
onboarding, SQL/RHEL workloads, monitoring and an optional bounded CPU scene.
Phase two supports the host plus explicitly selected guests, such as Windows
2022 and 2025 only; SQL and RHEL are optional. See
[small demos and incremental onboarding](PHASE-TWO.md#small-demos-and-adding-guests-later).
Optional [Run Command transfers](PHASE-TWO.md#optional-run-command-transfers)
copy small bundles and retrieve receipts through the existing Azure VM Agent
with `-UseRunCommandTransfer`, without storage setup. Manual transfer remains
the default. Existing [authenticated Blob transfers](PHASE-TWO.md#optional-authenticated-blob-transfers)
avoid repeated manual bundle/receipt copying after explicit storage/RBAC approval.
They do not enable notifications or schedule updates.
Optional checkpoint 11 adds three KQL alert rules and a single email Action
Group after separate approval. It runs only on the operator PC; see
[alerts and email](PHASE-TWO.md#11-optional-alerts-and-email).

See [Checkpoints 06-10](PHASE-TWO.md) for phase-two prerequisites, the bundle
transfer workflow, approvals, state and recovery.
After monitoring is configured, use the [Log Analytics KQL exploration guide](LOG-ANALYTICS-KQL.md)
to investigate telemetry freshness, CPU contention, SQL memory and Windows events
behind the workbook.

## Run

Use Windows PowerShell 5.1 or PowerShell 7 with Azure CLI and Bicep installed
(standalone `bicep`, or `az bicep install`). Sign in to the appropriate tenant
with `az login`, then run from the repository root:

```powershell
.\interactive-deployment\Start-Deployment.ps1
```

The script prompts for subscription ID, resource group, Azure region code, and
resource prefix. Values are saved in [deployment.json](deployment.json). On
later runs each saved value is displayed in brackets; press Enter to reuse it
or type a replacement. The script explicitly scopes Azure commands to the
selected subscription; it does not change your Azure CLI default subscription.
Region discovery uses a subscription-scoped ARM REST request because
`az account list-locations` does not accept `--subscription`.
An alternative defaults file can be supplied with `-ConfigurationPath`.
The default is checkpoint 1; select another checkpoint with `-Checkpoint 2`,
`-Checkpoint 3` through `-Checkpoint 11`.

The prefix must contain **1-8 lowercase letters/digits, starting with a letter**.
For example, prefix `demo` produces:

| Resource | Name |
|---|---|
| Virtual network | `vnet-demo` |
| Lab subnet | `snet-demo` |
| NAT gateway / public IP | `nat-demo` / `pip-demo-nat` |
| Basic Bastion / public IP | `bas-demo` / `pip-demo-bastion` |
| Log Analytics workspace | `law-demo` |

`AzureBastionSubnet` is an Azure-required name and is never prefixed. The VNet
uses `10.50.0.0/16`, with lab subnet `10.50.1.0/24` and Bastion subnet
`10.50.250.0/26`. The private lab subnet has explicit NAT outbound access.
The workspace uses the Analytics pay-as-you-go SKU with 30-day retention.
Bastion provides browser access, not an internet-exposed RDP port on a VM.

All six foundation resources and any resource group created by this checkpoint
receive `Workload=ArcMonitor` and `Environment=Lab`, in addition to existing
deployment tags. Existing resource-group tags are left unchanged. Subnets do not
support tags. Rerunning the checkpoint previews and applies these tags to
installer-managed resources; read-back verification requires both values.

## Approvals and prerequisites

- The selected subscription must be accessible and Enabled. The operator needs
  permission to deploy the foundation resources and, if necessary, create the
  resource group. Azure validation/what-if errors stop deployment.
- `Microsoft.Network` and `Microsoft.OperationalInsights` must already be
  registered. Missing registrations are reported for a subscription administrator;
  the script never registers them or changes policies/RBAC.
- The selected region must be listed for the subscription. Actual service
  availability, Azure Policy and applicable quotas are additionally evaluated by
  Azure during preview/deployment; a listed region is not a capacity guarantee.
- If the resource group is absent, type `CREATE` to create it before preview.
  An existing group's metadata location is displayed and left unchanged; all new
  resources use your selected region.
- Review the Azure what-if summary and full local `what-if.json`, then type
  `DEPLOY` to approve the foundation. The preview is not a price quote.
- **Bastion, NAT, public IPs and Log Analytics incur charges.** No budget or
  automatic teardown is configured. Deleting resources is a separate decision.

## Recovery and verification

State, generated ARM/parameter files and previews are stored under the
git-ignored `.local\<subscription>\<resource-group>\<prefix>\` directory.
State contains no credentials. The root defaults file contains non-secret
settings only; do not put passwords or tokens in either file.

Rerun the same entry point after interruption. It always reads Azure again,
checks resource ownership/location, and previews an incremental deployment;
it never trusts a previous Completed flag. Existing same-name resources without
the installer's `managedBy=interactive-deployment` and matching `labPrefix`
tags are rejected instead of adopted. Unrelated resources are not removed.
Managed resources are reconciled to the template: review property changes in
what-if, especially before rerunning against a VNet you have manually modified.
Do not run two installers concurrently against the same target.

Success requires read-back of all six Azure resources, their provisioning state,
region and ownership tags, subnet prefixes/NAT attachment, static Standard public
IPs, Basic Bastion wiring, and workspace configuration/outputs. Failed deployment
or verification is recorded as Failed, never Completed. A process killed during
deployment can leave InProgress state; rerun and revalidate. Cancellation or failure
does not automatically delete a newly created resource group or partial resources.

## Next checkpoints

### Checkpoint 02 - provision the Hyper-V host

After checkpoint 01 reports success:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 2
```

Press Enter to reuse the same four saved inputs, then choose a host size by
entering `Standard_E8s_v6`, `Standard_E8s_v7` or `Standard_D16s_v6`. The choice is saved as
`hostVmSize` in `deployment.json` and reused on Enter in later runs. Older
defaults files automatically start with `Standard_E8s_v6`; checkpoint 01 also
preserves a previously selected host size without prompting for it.

| Host option | Capacity | Required available family and regional quota |
|---|---|---|
| `Standard_E8s_v6` (default) | 8 vCPUs / 64 GiB | 8 vCPUs in ESv6 and 8 total regional vCPUs |
| `Standard_E8s_v7` | 8 vCPUs / 64 GiB | 8 vCPUs in the SKU-reported family and 8 total regional vCPUs |
| `Standard_D16s_v6` | 16 vCPUs / 64 GiB | 16 vCPUs in DSv6 and 16 total regional vCPUs |

D16s_v6 can use your existing **DSv6** quota while ESv6 approval is pending.
Quota for another D-series family (for example Ddsv6) is not interchangeable.
D8s_v6 is not offered because its 32 GiB RAM cannot fit the planned 44 GiB of
static guest memory. All offered sizes support nested virtualization and require
accelerated networking.

**Demo caveat:** the original 12-busy-vCPU scene intentionally exceeds an
8-vCPU host. A 16-vCPU D16s_v6 host changes that contention behavior; the scene
will need tuning. Selecting D16s_v6 does not adjust workloads or dashboard
assumptions automatically.

Checkpoint 02 requires the
Completed foundation state and verifies its scope and live VNet/NAT/Bastion
before proceeding. It does not replay checkpoint 01 or change the Azure default
subscription.

| Resource / setting | Value for prefix `demo` |
|---|---|
| VM / Windows computer name | `vm-demo` |
| Size | Selected E8s_v6, E8s_v7 or D16s_v6 option above |
| OS | Windows Server 2025 Datacenter Gen2 x64, exact image version resolved before preview |
| Security type | Standard, not Trusted Launch |
| NIC | `nic-demo`, accelerated networking enabled, dynamic private IP in `snet-demo` |
| OS disk | `disk-demo-os`, 128 GiB Premium SSD |
| Data disk | `disk-demo-data`, 512 GiB Premium SSD, LUN 0, ReadWrite caching |
| Administrator | `labadmin` |
| Access | Existing Basic Bastion; no VM public IP or NIC NSG |
| Updates | Automatic updates disabled; Manual patch mode |
| Diagnostics / agent | Managed boot diagnostics; Azure VM agent stays enabled for bootstrap |

All four resources, including the VM-created OS disk, receive
`Workload=ArcMonitor`, `Environment=Lab`, and the installer ownership tags.
The host template tags the OS disk after VM creation. Disks and NIC are
configured to detach, not be deleted with the VM; teardown remains deliberate.
No Azure Hybrid Benefit is claimed.

Preflight checks `Microsoft.Compute` registration, the exact regional SKU and
its restrictions/capabilities, **the selected size's family and regional vCPU
requirements**, and the Windows image. If quota is insufficient, the script
stops before password prompts or Azure mutation; retry after approval. Quota
does not reserve capacity, and Azure deployment can still fail due to policy,
capacity or permissions.

Type `PREVIEW` to continue, provide and confirm a new password privately, review
the resource-ID-only Azure what-if, then type `DEPLOY` to approve the billable VM
and disks. Use 16-123 characters and at least three of uppercase, lowercase,
digits and symbols; do not include `labadmin`. Store the password in your
password manager. Do not run with a PowerShell transcript enabled.

The password is an ARM `secureString`, never a command-line argument, template
output, saved default, or checkpoint-state value. Azure CLI receives a temporary
parameter-file path. The file is created outside the repository in a uniquely
named `%LOCALAPPDATA%\ArcMonitorDeployment\Private\` subdirectory whose ACL is
restricted to your Windows account, SYSTEM and Administrators. In Azure Cloud Shell
(PowerShell on Linux), it is instead created under the system temporary directory
with owner-only permissions (mode `700`); `LOCALAPPDATA` and Windows ACL tools are
not required. Normal completion,
errors and cancellation remove that directory. If the terminal/process is
forcibly terminated, securely remove any leftover credential directory before
retrying. The preview uses resource IDs only, not full resource payloads.

Host state and the credential-free compiled template/preview are stored in
`.local\<subscription>\<resource-group>\<prefix>\host\`. Foundation state is
left intact. Success requires live read-back of VM settings, NIC/subnet
attachments, all disk sizes/SKUs/tags, power state and Azure VM agent readiness.
An existing VM is **verified only** without a deployment, password prompt, spare
quota requirement, password reset, resize, or start/restart. Configuration drift
or an incomplete existing VM fails for manual investigation instead of being
silently rebuilt. VM configuration errors list the mismatched fields with expected
and actual values; absent values are shown as `<missing>`.
VM settings are read with `az vm show` in checkpoints 02 and 03 because the
generic `az resource show` response can omit `securityProfile.securityType`.
The check still requires an explicit `Standard` value; missing security is not
assumed safe. After a successful rerun, checkpoint 02 replaces its Failed state
with Completed and verified outputs in `host\state.json`; the separate foundation
`state.json` is unchanged.
Selecting a different size for an existing VM fails verification;
it never silently resizes or replaces the VM. Owned unattached matching NIC/data disks from a failed
pre-VM attempt can be reused after preview; an orphan OS disk blocks creation.

After success, open the VM in Azure Portal, choose **Connect > Bastion**, and
sign in as `labadmin`. Verify desktop access manually. This checkpoint does not
claim that Bastion sign-in or nested Hyper-V has been tested by the script.

## Checkpoint 03: Hyper-V preparation and internal networking

After checkpoint 02 is Completed and you have verified Bastion access:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 3
```

Run this on your **operator PC**, not inside the VM. It reuses your saved inputs
and executes [the host payload](host/Configure-HyperV.ps1) through Azure VM Run
Command as `SYSTEM`. Your Azure account needs permission to read the VM/disks,
invoke Run Command and restart the VM (for example Virtual Machine Contributor
at the appropriate scope). Keep the Azure VM agent enabled and healthy.
Do not run two checkpoint instances against the same host concurrently.

The script checks the Completed host state, current ownership/tags, selected
VM size, Standard security, attached 512-GiB disk and running/agent readiness
before submitting a host inspection. There is no ARM what-if for in-guest changes.
Instead, each mutation stage has an explicit approval:

1. **`PREPARE`**: initial build only. Verifies that there is exactly one
   non-boot/non-system disk and it is 512 GiB. If RAW and `F:` is unused, brings
   that disk online if necessary, initializes GPT and formats it as NTFS,
   label `HyperV`, drive `F:`. Creates `F:\VMs`, `F:\ISO`, `F:\Build` and
   installs Hyper-V with management tools. This stage never restarts the host.
2. **`RESTART`**: approves the initial Hyper-V installation reboot only.
   Bastion disconnects. Press Enter to pause instead. The installation records
   its pre-install boot time in `F:\Build\hyperv-install.json`, so reruns
   cannot skip the reboot just because the role reports Installed.
3. **Rerun the same checkpoint 3 command after reboot**, once the VM agent is
   ready. The script does not claim completion immediately after restarting.
   It never starts a stopped/deallocated VM.
4. **`CONFIGURE`**: creates internal switch `VmNAT`, host-side address
   `192.168.100.1/24` with no default gateway, Windows `LocalNAT` for
   `192.168.100.0/24`, sets VM/VHD paths to `F:\VMs`, and enables Enhanced
   Session Mode. It does not create an external switch or alter the Azure NIC.

Existing formatted disks are **never reformatted**. A reusable lab disk must
already be the single online, writable GPT data disk with its only non-reserved
partition on `F:`, NTFS and label `HyperV`. Conflicting disks, drive letters,
switch types, NATs or host-adapter addresses stop for manual investigation.
An interruption between disk initialization and formatting can leave a partial
disk layout; inspect it manually rather than expecting automatic destructive
recovery. No disk, switch, NAT, address or route is deleted or replaced.

Guest creation is deferred: initial-build mutations are blocked if registered
nested VMs exist. Unrelated Windows pending reboots require a separate planned
maintenance decision; the script does not approve them automatically.
Keep this host reserved for the initial build during preparation/reboot.

State is saved in
`.local\<subscription>\<resource-group>\<prefix>\hyperv\state.json`, with
`RebootRequired`, `Cancelled`, `Failed` or `Completed` status.
Completion requires fresh read-back of the lab volume/directories, installed
Hyper-V role, running VMMS service, hypervisor presence, VM/VHD paths and
internal switch/IP/NAT. A completed rerun performs only inspection and verification,
even with existing guests. It does not prove a nested guest boots or reaches the
internet; that is verified when the first guest is built.

This checkpoint does **not** download ISOs, create nested VMs, install Arc,
change password-expiry policy/time zone, disable IMDS, patch Windows or enable
notifications. It deliberately adapts the relevant steps from
[host preparation](../docs/setup/06-host-os-hyper-v-and-guest-network.md)
rather than executing the original scripts, which require `HV-HOST-01` and
also download media/change host policy.

## Checkpoint 04: Windows guests

After checkpoint 03 is Completed, run on the **operator PC**:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 4
```

Choose a guest at the prompt (Enter retains the original WIN2022 default), or
specify `-GuestName`. With WIN2022 already verified, run these **one at a time**,
waiting for Completed before starting the next:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 4 -GuestName WIN2025-GUEST-01
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 4 -GuestName WIN2019-GUEST
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 4 -GuestName SQL2019-GUEST
```

These commands do not redeploy WIN2022. Each selected guest has its own managed
command and state. Resume with the **same guest name**, not just the same
checkpoint number.

No commands need to be pasted through Bastion. The script uses
[managed Azure VM Run Command](https://learn.microsoft.com/en-us/azure/virtual-machines/windows/run-command-managed)
for the long-running build and protected credential parameters. Your account
needs permission to deploy at the resource group, read the host and manage its
Run Command child resources. Keep the Azure VM agent enabled. Run only one
checkpoint at a time against the host; do not restart it during the build.

The sizes and identities match the [documented estate](../docs/setup/01-scope-architecture-and-success-criteria.md):

| Guest | Windows Server evaluation OS | vCPU / static RAM | IPv4 | Command suffix |
|---|---|---|---|---|
| `WIN2019-GUEST` | 2019 | 4 / 8 GiB | `192.168.100.11` | `win19` |
| `WIN2022-GUEST` | 2022 | 4 / 8 GiB | `192.168.100.12` | `win22` |
| `WIN2025-GUEST-01` | 2025 | 4 / 8 GiB | `192.168.100.13` | `win25` |
| `SQL2019-GUEST` | **2022** (SQL engine deferred) | 4 / **12 GiB** | `192.168.100.15` | `sql19` |

Shared settings:

| Setting | Value |
|---|---|
| OS edition | Standard Evaluation, Desktop Experience, x64 |
| Hyper-V generation | 2 |
| OS disk | `F:\VMs\<GuestName>.vhdx`, 127-GiB dynamic VHDX |
| Switch / subnet | `VmNAT`, `192.168.100.0/24` |
| Gateway / DNS | `192.168.100.1`; `8.8.8.8`, `1.1.1.1` |
| Host lifecycle | Guest auto-start after 30 seconds; Save on host shutdown; no automatic checkpoints |

WIN2025 preserves the manual's full Hyper-V/DNS name `WIN2025-GUEST-01`
and Windows NetBIOS name `WIN2025-GUEST-0`. Its first installation performs
one guest-only reboot after setting the full DNS name. Verification waits for
that name, not merely a ping or available PowerShell Direct endpoint. Existing
guests are never renamed or restarted by the checkpoint.

**CPU-contention goal:** the four Windows guests assign 16 vCPUs / 36 GiB.
Adding RHEL last (4 vCPU / 8 GiB) brings the total to **20 vCPUs / 44 GiB**.
The later CPU scene burns only WIN2019, WIN2022 and WIN2025: **12 busy vCPUs
on the 8-vCPU E8 host**. SQL stays available and RHEL is the light nginx
victim, not additional load generators. On D16 the same 12 busy vCPUs do not
oversubscribe the 16-vCPU host; the script warns but never resizes it.
Provisioning these guests does not start any CPU load scene.

For contention without SQL/RHEL installation, keep the four Windows guests,
leave RHEL unselected, and choose `-WorkloadMode CpuOnly` at checkpoint 8.
SQL2019-GUEST is then a passive Windows observer; no SQL ISO or engine is
required. Complete monitoring at checkpoint 9 before running 10. The original
full-workload path remains the default. See the [CPU-only quickstart](QUICKSTART-DEMO.md#10-optional-cpu-contention-scene).

1. Review the summary and Microsoft evaluation terms, then type **`BUILD`**.
   This authorizes downloading the official evaluation ISO and unattended
   acceptance of its license terms for your authorized lab use. The evaluation
   is time-limited, not a production license.
2. Enter and confirm a **separate guest password**. The builder sets this
   password for the guest's `labadmin` and built-in Administrator accounts.
   Save it in your password manager; do not reuse the Azure host password.
   For an existing guest, supply its existing password; it is never reset.
3. Keep the terminal open while the script reports managed-command execution
   state. Download, offline image application and first boot can take tens of
   minutes. Execution is capped at two hours; local observation waits up to
   125 minutes.
4. If the terminal closes or polling fails, rerun **the same checkpoint 4
   command with the same `-GuestName`**. An active managed command is observed rather than replaced;
   resuming does not ask for another password. A completed execution missed
   by the previous observer can also be recovered.

Status polling passes API version and `$expand` through `az rest
--url-parameters` separately, avoiding `&` command-separator interpretation by
the Windows `az.cmd` launcher.

The script checks Completed checkpoint 03 state and current Azure host
ownership/configuration/readiness before submission. The host payload checks
the Hyper-V service, `F:` volume/directories and internal switch/NAT/gateway.
Before a new guest it requires at least **150 GiB free disk** and the guest's
static RAM plus **4 GiB headroom** free on the host: 12 GiB for a Windows
neighbour, **16 GiB for SQL2019-GUEST**. It rejects an occupied guest IP or
orphan guest VHDX. An active or unknown-status managed command on the same host
blocks a different guest build. This is not a distributed lock: do not run
multiple operators/checkpoints concurrently.

Missing media is downloaded to `F:\ISO\WindowsServer<year>.partial.iso`; it is
promoted to `WindowsServer<year>.iso` only after mounting and checking the x64
Standard Evaluation Desktop Experience image. Expected builds are 17763
(2019), 20348 (2022), and 26100 (2025). SQL2019-GUEST reuses the 2022 media.
The temporary file retains the `.iso` extension so `Get-DiskImage` can select
the ISO provider before mounting. Older `WindowsServer2022.iso.partial` downloads
are not reused or deleted automatically; a retry downloads to the corrected name.
Existing ISO files undergo the same checks; an already mounted ISO is not
silently detached. The new-build result records SHA-256 for audit. This hash is
not a comparison with an independently published Microsoft checksum.

The [host payload](host/Build-WindowsGuest.ps1) reuses the repository's
[Windows builder](assets/build-guest.ps1), embedded in the compiled Bicep
template rather than fetched as executable code from the internet.
Keep the [assets folder](assets/) with the checkout when copying it to
Cloud Shell or another workspace: Bicep reads the builder at compile time.
`-ExpectedHostName` adapts its original `HV-HOST-01` guard to this lab's host;
the original default is unchanged. `-ProtectBuildFiles` restricts the VHDX
to SYSTEM/Administrators before writing the temporary answer file.
`-CompleteDnsNameRestart` enables the initial WIN2025 naming reboot only;
the original builder's default remains no automatic naming reboot.
The [shared guest plan](shared/Get-WindowsGuestPlan.ps1) supplies the same
identity/media/sizing mapping to the operator and embedded host payload.
No stale disk deletion is enabled.

The managed child resource is `vm-<prefix>/rc-<prefix>-<suffix>` (suffix from
the guest table), tagged
`Workload=ArcMonitor` and `Environment=Lab` along with ownership tags. It uses
an asynchronous execution, an explicit timeout and a unique execution ID.
Provisioning success **alone is not completion**: the script polls instance
view, requires Succeeded with exit code zero, and validates the matching
structured verification result.

Completion requires the expected running Hyper-V hardware/lifecycle settings
and PowerShell Direct verification of Windows identity/build, guest IP/gateway/
DNS, outbound HTTPS, completed first boot, removal of Panther answer XML,
enabled administrator account, password-never-expires lab policy, notify-only
updates and UTC+7 time zone. PowerShell Direct becoming available or a successful
ping is not sufficient. No Windows activation, updates, SQL engine, RHEL, Arc or host
reboot is performed.

State is saved separately in
`.local\<subscription>\<resource-group>\<prefix>\windows-guest\state.json`.
That original path remains unchanged for WIN2022. Additional guests save to
`windows-guest\<GuestName>\state.json` below the same lab scope, preserving
the existing WIN2022 state and job. There is no single state flag claiming all
guests are ready; each guest must pass its own verification.
A matching existing guest is **verified only**; a stopped or mismatched guest
fails without being started, rebuilt, resized or restarted. A completed rerun
requires `BUILD` approval and the existing password for fresh verification.
Partial/failed builds preserve the VM/VHDX for manual investigation instead of
automatically deleting them. Connection failure while observing an active job
retains its execution ID and Running status with an error so it can be resumed.

### Credential handling

- The Bicep password parameter is secure and passed only through managed
  Run Command `protectedParameters`, not ordinary parameters or operator-PC
  CLI arguments. This protects transport/control-plane handling, not the
  password from privileged administrators of the host or guest.
- The operator PC temporarily writes it in a uniquely named restricted
  directory under `%LOCALAPPDATA%\ArcMonitorDeployment\Private`, then removes
  that directory after submission. Azure Cloud Shell uses a uniquely named
  system temporary directory with owner-only permissions (mode `700`) instead.
  Forced process termination can interrupt
  cleanup; securely remove only the abandoned private directory before retrying.
- Windows unattended setup temporarily stores the password **inside the
  protected guest VHDX**. First boot deletes the answer files, and verification
  fails if Panther answer XML remains. A failed/interrupted build can retain
  those credentials: treat the VHDX as sensitive and restrict access until
  setup/cleanup has been investigated. Do not copy it as an ordinary artifact.
- Passwords are not stored in deployment defaults or checkpoint state. Never
  enable PowerShell transcripts or Azure CLI debug logging during submission.

## Checkpoint 05: guided RHEL installation

After the Windows builds finish, stage your **authorized RHEL 9.4 x86_64
Binary DVD** at `F:\ISO\rhel-9.4-x86_64-dvd.iso` on the Azure host, then run
from the **operator PC**:

```powershell
.\interactive-deployment\Start-Deployment.ps1 -Checkpoint 5
```

This uses Azure VM Run Command with the same host VM agent/permissions as
checkpoint 03. No Red Hat account credentials or Linux passwords are passed
through Azure. It does not download the ISO or accept Red Hat terms for you.
Only one operator/checkpoint should run against the host at a time.

The script requires Completed checkpoint 03 state and checks live host
ownership, Standard security, VM size and agent readiness. Active or
unknown-status managed commands block preparation, so finish the Windows
builds first. It does not require the Windows checkpoint state files to be
Completed, but it does not certify those guests either.

Before creating anything, the host payload validates the lab volume,
switch/NAT/gateway, absence of an orphan RHEL VHDX, at least **150 GiB free disk
and 12 GiB free RAM**, and no observed conflict on `192.168.100.14`.
It mounts the staged DVD, checks `.treeinfo` for RHEL 9.4/x86_64 and requires
BaseOS/AppStream packages and UEFI/stage2 installer files (not the Boot ISO).
It dismounts only the media it mounted; an existing host mount blocks preparation.
These content checks are not a cryptographic authenticity check: obtain the
DVD through your authorized Red Hat account and verify Red Hat's published
checksum yourself.

Type **`CREATE`** to authorize:

| Setting | Value |
|---|---|
| VM | `RHEL94-GUEST` |
| Hardware | Generation 2; 4 vCPU; 8 GiB static RAM |
| OS disk | `F:\VMs\RHEL94-GUEST.vhdx`, 127-GiB dynamic VHDX |
| Network | `VmNAT`; planned guest address `192.168.100.14/24` |
| Secure Boot | On, **Microsoft UEFI Certificate Authority** template |
| Lifecycle | Auto-start, 30-second delay; Save on host shutdown; no automatic checkpoints |
| Installer | Staged DVD attached and first in boot order; new VM started |

This does not change Windows guests, host networking, host power state, SQL,
Arc, Red Hat registration or collectors. No CPU load is started.

### Finish Linux setup through the host console

1. Connect to the Azure host through **Bastion**.
2. Open **Hyper-V Manager > RHEL94-GUEST > Connect**, or run this on the host:
   ```powershell
   vmconnect.exe localhost RHEL94-GUEST
   ```
3. If the installer boot menu has timed out, use VMConnect/Hyper-V Manager
   deliberately to boot the installer; the checkpoint never automatically
   restarts an existing guest.
4. Follow [the RHEL installation guide](../docs/setup/08-rhel-guest-and-linux-collectors.md):
   choose RHEL 9.4 **Server**, English, and automatic storage on the intended
   blank 127-GiB guest disk. Keep root login disabled; create `labadmin` with
   wheel/admin membership and a private password.
5. Set hostname `RHEL94-GUEST`, IP `192.168.100.14/24`, gateway
   `192.168.100.1`, DNS `8.8.8.8,1.1.1.1`, time zone `Asia/Bangkok`;
   keep SELinux **Enforcing**.
6. After installation, eject its DVD in Hyper-V settings and reboot the
   **guest**, not the host, into the installed OS.
7. From the host, connect with:
   ```powershell
   ssh -l labadmin 192.168.100.14
   ```
   Verify the SSH host key through the guest console before accepting it.
   Inside RHEL, check `cat /etc/redhat-release`, `hostnamectl`, `ip -br addr`,
   `ip route show default`, `sudo -v` and `getenforce`. Follow the guide for
   authorized Red Hat registration, nginx and observers; none are installed
   by this checkpoint.

### State and reruns

State is separate:
`.local\<subscription>\<resource-group>\<prefix>\rhel-guest\state.json`.
Successful hardware preparation records **`AwaitingInstallation`**, not
Completed. The reported IP is the **planned** address, not proof Linux uses it.
An installer boot, running VM or SSH port alone does not verify the OS,
network, authorization or observers. Automated Linux/SSH verification and a
Completed transition remain a later step.

Rerunning checkpoint 05 checks an existing guest's hardware/firmware and shows
the guide without asking for a password, recreating, starting, restarting,
reattaching the DVD or changing its settings. This works after the DVD has
been ejected, even if the staged ISO has been removed. Mismatched or partial
VMs and orphan disks stop for manual investigation; nothing is automatically
deleted or repaired.

The resulting intended estate is 20 assigned vCPUs / 44 GiB RAM. Keep
RHEL as the light nginx victim and SQL available during the later scene;
only the three Windows neighbours produce the intended 12 busy vCPUs.
That oversubscribes an E8 host, not a D16 host.

### Remaining work

Automated Linux verification, SQL engine/data/log-disk setup and Arc/monitoring
integration remain to be implemented in the interactive flow.
The guests are not yet Arc-ready: IMDS
protection/Arc onboarding is a later checkpoint. Keep the Azure VM agent enabled
until that checkpoint explicitly transitions the host to Arc.
The secondary-region Change Tracking workspace is deferred until the management
checkpoint so this first checkpoint does not silently deploy outside your chosen
region.

Reusable scripts and monitoring payloads are included in [assets](assets/);
no sibling lab-kit checkout is required. The payloads retain their original
defaults; the interactive checkpoints supply the planned host identity and map
monitoring payloads to the selected deployment scope.

## Offline validation

```powershell
.\interactive-deployment\tests\Test-Foundation.ps1
.\interactive-deployment\tests\Test-Host.ps1
.\interactive-deployment\tests\Test-HyperV.ps1
.\interactive-deployment\tests\Test-WindowsGuest.ps1
.\interactive-deployment\tests\Test-WindowsGuestHost.ps1
.\interactive-deployment\tests\Test-RhelGuest.ps1
.\interactive-deployment\tests\Test-Participants.ps1
.\interactive-deployment\tests\Test-PhaseTwo.ps1
.\interactive-deployment\tests\Test-PhaseTwoHost.ps1
.\interactive-deployment\tests\Test-Alerts.ps1
.\interactive-deployment\tests\Test-BundleTransfer.ps1
bicep build .\interactive-deployment\infra\foundation.bicep --stdout
bicep build .\interactive-deployment\infra\host.bicep --stdout
bicep build .\interactive-deployment\infra\windows-guest.bicep --stdout
bicep build .\interactive-deployment\infra\bundle-storage.bicep --stdout
```

The PowerShell tests mock Azure CLI, Bicep and prompts; they do not sign in or
deploy anything. Hyper-V tests also mock all host storage, role and networking
commands, including reboot/resume. Host provisioning tests use real restricted
ACLs on temporary Windows directories. Real Bicep compilation validates the
infrastructure separately, including protected credential placement for the
managed guest command. Guest payload tests stub the original DISM/VHD builder;
RHEL tests mock ISO metadata, Hyper-V creation and existing-VM preservation.
Actual guest installations still require live lab validation.
