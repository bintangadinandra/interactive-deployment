# Explore the demo with Log Analytics and KQL

Use this guide after checkpoint 09 has configured monitoring. Checkpoint 10
generates CPU load; these queries let you investigate the telemetry behind the
workbook, not just look at its charts. No new deployment or ingestion is required.

## 1. Understand the data

```text
Host / guests: performance counters, Windows events, SQL collector files
    -> Azure Monitor Agent (AMA), following Data Collection Rules (DCRs)
    -> Log Analytics workspace tables
    -> KQL queries in Logs, workbooks, or a Grafana Azure Monitor data source
```

Arc provides machine management and enables agent deployment/DCR association.
It does not automatically collect everything. DCRs specify collection and
routing; AMA sends the data; the workspace stores it; the workbook queries it.

| Table | What this demo collects | What you can explore |
|---|---|---|
| `Heartbeat` | Agent heartbeat records | Which selected machines are reporting, and how recently |
| `Perf` | Windows guest, Hyper-V host, and optional SQL performance counters | CPU utilization, scheduling wait, memory, disk, network, SQL activity |
| `Event` | Selected Windows System/Application and Hyper-V administrative events | Warnings, errors, and selected service state changes |
| `HvSqlMemory_CL` | Optional SQL collector JSON records | SQL memory allocation, configured ceiling, OS available memory, pending grants |
| `HvLinuxDisk_CL` | Optional RHEL disk collector records | Linux disk latency; not needed for the Windows-only scene |

The configured counter lists are in the [host DCR](assets/dcr/dcr-hyperv-host.json),
[Windows DCR](assets/dcr/dcr-windows-guests.json), and
[SQL DCR](assets/dcr/dcr-sql-servers.json). The focused
[workbook queries](shared/Monitoring.ps1) use the same tables.

**Not present today:** checkpoint-10 SQL query latency samples are saved in
`sqlLatency` in the checkpoint receipt, not in a Log Analytics table. KQL cannot
query that local receipt automatically. CPU graphs and SQL memory records are
not substitutes for measured query latency. This guide does not add latency
ingestion, Prometheus, Grafana provisioning, or new alerts.

## 2. Open Logs and set your scope

1. In Azure portal, open your Log Analytics workspace (for example, `law-arcmcs`).
2. Open **Logs** and use the KQL query editor.
3. Replace the subscription/resource-group placeholders below. Adjust the
   selected names to your checkpoint-09 participants, including the host.
4. **Paste this header before each query body below.** Run one query at a time.
   Keep the portal time picker compatible with the query's time window; do not
   leave it restricted to a more recent period when investigating an older run.

```kusto
let QueryStart = ago(1h);
let QueryEnd = now();
let ArcPrefix = tolower("/subscriptions/<SUBSCRIPTION_ID>/resourceGroups/<RESOURCE_GROUP>/providers/Microsoft.HybridCompute/machines/");
let SelectedMachines = dynamic([
    "vm-arcmcs",
    "win2019-guest",
    "win2022-guest",
    "win2025-guest-01",
    "sql2019-guest"
]);
```

These queries filter by the Arc resource ID prefix and selected resource names,
not just `Computer`. Keep `SelectedMachines` lowercase. This avoids mixing
same-named machines in other subscriptions/groups, and avoids the Windows
15-character computer-name truncation seen on `WIN2025-GUEST-01`.

For older demonstrations, replace the two time definitions with explicit UTC:

```kusto
let QueryStart = datetime(2026-12-29T03:00:00Z);
let QueryEnd = datetime(2026-12-29T03:15:00Z);
```

Change these example timestamps to your actual run. Logs can arrive after the
event occurred, and retention limits how far back you can query.

## 3. Are all selected machines reporting?

**Question:** Is missing data a monitoring problem rather than a quiet workload?

```kusto
print ArcMachine = SelectedMachines
| mv-expand ArcMachine to typeof(string)
| join kind=leftouter (
    Heartbeat
    | where TimeGenerated between (QueryStart .. QueryEnd)
    | where tolower(_ResourceId) startswith ArcPrefix
    | extend ArcMachine = tolower(tostring(split(_ResourceId, "/")[-1]))
    | where ArcMachine in (SelectedMachines)
    | summarize LastHeartbeat = max(TimeGenerated), Samples = count() by ArcMachine
) on ArcMachine
| extend AgeAtWindowEndMinutes = datetime_diff("minute", QueryEnd, LastHeartbeat)
| extend Coverage = case(
    isnull(LastHeartbeat), "No heartbeat in selected window",
    LastHeartbeat < QueryEnd - 10m, "Older than 10 minutes",
    "Recent")
| project ArcMachine, Coverage, LastHeartbeat, AgeAtWindowEndMinutes, Samples
| order by ArcMachine asc
```

The left join keeps machines with no records visible. For a live check, use
`QueryEnd = now()`. For a historical window, freshness is measured at that
window's end, not today.

A recent heartbeat does not prove every DCR stream is healthy. An old/missing
heartbeat does not by itself prove the VM is down: investigate Arc connectivity,
AMA processes/configuration, DCR associations, and ingestion separately.

## 4. Discover the counters actually arriving

**Question:** What can we query without assuming a counter exists?

```kusto
Perf
| where TimeGenerated between (QueryStart .. QueryEnd)
| where tolower(_ResourceId) startswith ArcPrefix
| extend ArcMachine = tolower(tostring(split(_ResourceId, "/")[-1]))
| where ArcMachine in (SelectedMachines)
| summarize Samples = count(), LastSeen = max(TimeGenerated),
    ExampleInstances = make_set(InstanceName, 5)
    by ArcMachine, ObjectName, CounterName
| order by ArcMachine asc, ObjectName asc, CounterName asc
```

This is the best starting point for building additional queries. DCR configuration
is collection intent, not proof that a particular counter produced records.
SQL counter object names can differ for named instances; inspect them before
writing an exact-name filter.

For schema discovery, run a table name followed by `| getschema` as a separate
query, for example `Perf | getschema`. Only query optional custom tables when
their workloads were selected and their schemas were deployed.

## 5. Which guests are busy?

**Question:** Are the three CPU-load actors busy while the SQL guest is an observer?

```kusto
Perf
| where TimeGenerated between (QueryStart .. QueryEnd)
| where tolower(_ResourceId) startswith ArcPrefix
| extend ArcMachine = tolower(tostring(split(_ResourceId, "/")[-1]))
| where ArcMachine in (SelectedMachines)
| where ObjectName in ("Processor", "Processor Information")
    and CounterName == "% Processor Time"
    and InstanceName in~ ("_Total", "total")
| summarize CpuPercent = avg(CounterValue)
    by bin(TimeGenerated, 1m), ArcMachine
| render timechart
```

Expect activity on `win2019-guest`, `win2022-guest`, and `win2025-guest-01`.
The SQL guest can also consume CPU for its own workload/probe. Its CPU percentage
alone does not reveal how long Hyper-V made it wait to be scheduled.

## 6. Is the shared host CPU saturated?

**Question:** Do the guests compete for a busy physical scheduling capacity?

```kusto
Perf
| where TimeGenerated between (QueryStart .. QueryEnd)
| where tolower(_ResourceId) startswith ArcPrefix
| extend ArcMachine = tolower(tostring(split(_ResourceId, "/")[-1]))
| where ArcMachine in (SelectedMachines)
| where ObjectName == "Hyper-V Hypervisor Logical Processor"
    and CounterName == "% Total Run Time"
    and InstanceName == "_Total"
| summarize HostCpuPercent = avg(CounterValue)
    by bin(TimeGenerated, 1m), ArcMachine
| render timechart
```

This counter is collected on the Hyper-V host. Do not sum per-processor
percentages or confuse this chart with one guest's CPU utilization.

## 7. Which guests are waiting for CPU?

**Question:** Does scheduling wait rise during the contention scene?

```kusto
Perf
| where TimeGenerated between (QueryStart .. QueryEnd)
| where tolower(_ResourceId) startswith ArcPrefix
| extend ArcMachine = tolower(tostring(split(_ResourceId, "/")[-1]))
| where ArcMachine in (SelectedMachines)
| where ObjectName == "Hyper-V Hypervisor Virtual Processor"
    and CounterName == "CPU Wait Time Per Dispatch"
    and InstanceName contains ":"
| extend Guest = tolower(tostring(split(InstanceName, ":")[0]))
| where Guest in (SelectedMachines)
| summarize MeanWaitNs = avg(CounterValue)
    by bin(TimeGenerated, 1m), Guest
| extend MeanWaitMicroseconds = MeanWaitNs / 1000.0
| project TimeGenerated, Guest, MeanWaitMicroseconds
| render timechart
```

The record's resource ID identifies the **host collecting the counter**;
`InstanceName` attributes it to the guest/virtual processor. This query averages
the available virtual-processor counter samples for each guest, not individual
dispatch events. It is not a percentile of SQL query latency.

Keep scheduling wait on its own chart: it is time, whereas CPU utilization is a
percentage. Increased wait alongside host saturation supports a contention
explanation; neither metric alone proves an application slowdown.

### Compare before, during, and after load

Use the same header, with a window covering all three periods. Replace the two
UTC timestamps with the actual **worker-load** start/end, not the start of
credential prompts or the whole checkpoint.

```kusto
let LoadStart = datetime(2026-12-29T03:05:00Z);
let LoadEnd = datetime(2026-12-29T03:09:00Z);
Perf
| where TimeGenerated between (QueryStart .. QueryEnd)
| where tolower(_ResourceId) startswith ArcPrefix
| extend ArcMachine = tolower(tostring(split(_ResourceId, "/")[-1]))
| where ArcMachine in (SelectedMachines)
| where ObjectName == "Hyper-V Hypervisor Virtual Processor"
    and CounterName == "CPU Wait Time Per Dispatch"
    and InstanceName contains ":"
| extend Guest = tolower(tostring(split(InstanceName, ":")[0]))
| where Guest in (SelectedMachines)
| extend Phase = case(TimeGenerated < LoadStart, "Before load",
    TimeGenerated < LoadEnd, "During load", "After load")
| summarize Samples = count(), MeanWaitMicroseconds = avg(CounterValue) / 1000.0,
    MaxWaitMicroseconds = max(CounterValue) / 1000.0 by Guest, Phase
| order by Guest asc, Phase asc
```

Choose quiet, comparable before/after windows without other load runs.
Host and Windows counters are sampled every **60 seconds**; SQL counters every
**15 seconds**. A 60-second scene may yield only one or two host samples, and
counter sampling can straddle phase boundaries. For a richer infrastructure
comparison, use a longer scene within the existing 30-900-second limits.
Do not treat missing phase rows as zero wait, or these phases as the SQL probe's
exact baseline/contention/recovery samples.

## 8. What is SQL doing with memory? (SQL workload only)

**Question:** What are SQL's allocation, configured ceiling, and OS memory headroom?

```kusto
HvSqlMemory_CL
| where TimeGenerated between (QueryStart .. QueryEnd)
| where tolower(_ResourceId) startswith ArcPrefix
| extend ArcMachine = tolower(tostring(split(_ResourceId, "/")[-1]))
| where ArcMachine in (SelectedMachines)
| summarize SqlAllocatedMB = avg(TotalMemoryMB),
    SqlConfiguredCeilingMB = avg(MaxMemoryMB),
    OsAvailableMB = avg(OsAvailableMB)
    by bin(TimeGenerated, 1m), ArcMachine, Instance
| render timechart
```

All three values are MB, but they describe different things. The configured
ceiling is not the amount SQL currently uses and is not a cap on every allocation
in the SQL process. SQL using memory for cache is not automatically a problem.

For a separate view of query-workspace pressure, replace the `summarize` above
with the following and retain `| render timechart`:

```kusto
| summarize MaxPendingGrants = max(PendingGrants)
    by bin(TimeGenerated, 1m), ArcMachine, Instance
```

Pending grants indicate waiting for query memory, not CPU scheduling wait.
Zero pending grants does not exclude every memory issue.
In `CpuOnly` mode this custom table may not exist; skip this section.

## 9. Were there Windows or Hyper-V events nearby?

**Question:** Is there an operational warning/error to investigate around the run?

```kusto
Event
| where TimeGenerated between (QueryStart .. QueryEnd)
| where tolower(_ResourceId) startswith ArcPrefix
| extend ArcMachine = tolower(tostring(split(_ResourceId, "/")[-1]))
| where ArcMachine in (SelectedMachines)
| project TimeGenerated, ArcMachine, EventLog, Source, EventID,
    EventLevelName, RenderedDescription
| order by TimeGenerated desc
| take 100
```

Only the event channels/filters configured in the DCR are collected; this is not
the guest's complete Event Viewer history. Selected Service Control Manager
events can include informational service transitions. No rows can simply mean
no matching events occurred. Review messages before sharing them with customers.

## 10. Turn exploration into a customer demonstration

1. **Establish coverage:** show selected-machine heartbeats and available counters.
2. **Show the quiet state:** guest utilization, host utilization, guest scheduling wait.
3. **Run checkpoint 10:** observe the three load actors and the shared host.
4. **Explain impact:** show scheduling wait on the SQL observer, then compare the
   separately recorded SQL latency results if `-MeasureSqlLatency` was used.
5. **Show recovery:** verify the load ends and infrastructure metrics return toward
   baseline. Say what the measured evidence supports, not that slowdown is guaranteed.

You can save queries in the portal, add query/chart steps to a workbook, or reuse
KQL through a Grafana Azure Monitor data source with appropriate workspace access.
An alert is a separate scheduled query rule with a threshold, evaluation window,
and notification configuration; merely running or saving KQL does not enable one.
See [optional checkpoint 11](PHASE-TWO.md#11-optional-alerts-and-email).

Queries do not modify the machines or DCRs. Azure query/ingestion charges and
workspace/table retention still apply. If a query errors, check scope, permissions,
table existence and schema; do not present a failed query as a zero-valued result.
If it succeeds with no rows, check the UTC window, selected resource names,
counter inventory, workload selection, and collection freshness first.
