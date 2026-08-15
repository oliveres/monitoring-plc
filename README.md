# Monitoring PLC

System monitoring agent for **remote PLCs and flash-backed edge devices**.
Part of the [monitoring-stack](https://github.com/oliveres/monitoring-stack) family.

Built and tested on a **UniPi Patron** (Unipi Zulu, i.MX8MM, arm64, 982 MB RAM)
running Debian 12 and Node-RED.

## Scope

**In scope:** health of the machine itself - CPU, RAM, filesystem, temperature,
uptime - plus shipping its journal to Loki.

**Out of scope:** process data, and whether flows are producing anything.

The second exclusion is the deliberate one. The failure that actually happens on
these sites is not Node-RED crashing - it practically never does - but flows
stalling while the process stays perfectly healthy. Process liveness would
report all clear through exactly the outage you care about, so it is not the
signal to build on.

That question is answered at the MQTT broker instead. Every site publishes
there, so one place sees the whole fleet, and "site X stopped sending" needs no
configuration on twenty machines. Combined with this agent it also becomes
diagnostic rather than just an alarm:

| agent reports | MQTT flowing | conclusion |
|---|---|---|
| yes | yes | healthy |
| yes | **no** | **machine alive, flows stalled** |
| no | no | link or machine down |
| no | yes | monitoring broken, site fine |

Errors arrive by a third path: Node-RED logs to stdout, systemd captures it,
promtail ships the journal to Loki.

```logql
{unit="node-red.service"} |~ "(?i)error|failed"
```

Add a Catch node calling `node.error()` for application-level detail. That is a
change in your flows; nothing here needs configuring for it.

## Why a separate repo

`monitoring-baremetal` and `monitoring-plc` both run a native Prometheus agent
under systemd, and today they share most of their shape. They optimise for
opposite things, though, and that divergence widens rather than narrows:

| | baremetal | plc |
|---|---|---|
| Optimises for | complete telemetry | flash lifetime, thin uplink |
| WAL | on disk, survives reboot | tmpfs, sacrificed on power loss |
| Scrape interval | 15-30s | 60s |
| Access | SSH, fixed IP | often behind NAT, no public IP |
| Physical access | rack, minutes away | rooftop, a truck roll away |
| Failure that matters | a sensor reading is wrong | the machine is unreachable |
| Log source | journald, incl. PVE tasks | journald, incl. Node-RED |

Folding both into one repo behind a profile flag would mean every future change
to either has to be checked against the other. Two small repos are cheaper than
one abstraction that has to keep straddling.

## What it installs

```
UniPi Patron
├── prometheus-node-exporter  :9100   from apt, systemd collector enabled
├── prometheus --agent        :9090   WAL in /run (tmpfs), remote-writes out
└── promtail                  :9080   journald -> Loki, positions in /run
                                        │
                                        ▼  HTTPS + Basic Auth via Caddy
                              central Prometheus / Loki
```

Node-RED is not scraped. It is already running on these machines and is left
alone.

Metrics arrive as `host=<HOSTNAME>`, `role=plc`, `site=<SITE>`. The `site` label
is how you group machines in Grafana without memorising serial numbers.

## Install

```bash
git clone https://github.com/oliveres/monitoring-plc
cd monitoring-plc
cp .env.example .env
$EDITOR .env
sudo ./install.sh
```

Then on the **central** server:

- `dashboards/plc-fleet.json` → `monitoring-grafana/provisioning/dashboards/`
- `dashboards/alerts-plc.yml` → central Prometheus rules directory

## Design notes

### The WAL is in tmpfs, deliberately

Every scrape is a write to the WAL, and on eMMC or an SD card that is the
dominant wear source. The agent therefore writes to `/run`, which is tmpfs.

Consequences:

- survives a service restart (`RuntimeDirectoryPreserve=yes`)
- survives a network outage - this is the buffer you actually want
- does **not** survive a power cut

The last point is an acceptable trade: a PLC that lost power was not scraping
during the outage either. To move the WAL onto disk, remove the two
`RuntimeDirectory` lines from the systemd unit and repoint `--storage.agent.path`.

Sizing: roughly 2000 series at 60s costs on the order of 1 MB/h. A Patron has
197 MB in `/run`, which is far more than the agent can accumulate before the
2-hour WAL limit stops it anyway.

### Buffering during an outage: about two hours

Agent mode writes every sample to the WAL and deletes it immediately after a
confirmed send. When the link drops, writes continue and deletions stop, so the
WAL becomes the buffer and drains automatically on recovery.

The ceiling is roughly two hours, and it is a property of the WAL rather than a
tunable. `--storage.agent.retention.max-time` looks like it should extend this;
[prometheus#11919](https://github.com/prometheus/prometheus/issues/11919) shows
it does not - a 9-hour outage still produced a 9-hour gap.

Two things must both hold for backfill to work:

1. the site stayed down for less than ~2h
2. the central Prometheus accepts out-of-order samples:

```yaml
storage:
  tsdb:
    out_of_order_time_window: 2h
```

Without the second, a recovered agent will replay data that the central server
then rejects, and the gap stays.

If sites routinely go dark for longer than two hours, Prometheus is the wrong
agent for them - `vmagent` buffers by disk size rather than by time. That is a
deliberate not-yet: it would mean a second agent to maintain, and it should be
adopted on evidence, not in anticipation.

### `sample_age_limit`

After a long outage the default behaviour is to replay the entire backlog before
sending anything current, which on a thin uplink means the dashboard stays stale
long after the link is back. `SAMPLE_AGE_LIMIT` (default 30m) discards samples
older than that so the queue catches up to the present immediately. Set it to
`0s` to always replay everything.

### Detecting a dead site

Push-based delivery means `up` does not exist while a site is offline - there is
no metric arriving to say so. Absence is the signal:

```promql
absent_over_time(up{role="plc"}[15m])
```

The same applies to the agent's own queue metrics: they explain an outage only
after it ends, because during it they cannot be delivered either.

### node_exporter comes from apt

Debian 12 ships 1.5.0, older than upstream. Taken deliberately: it updates with
the distro on a machine that is inconvenient to reach, and nothing here needs a
newer collector. Prometheus itself must come from upstream - agent mode uses the
`--agent` flag introduced in 3.0.

### Resource caps

The agent unit sets `MemoryMax=192M`, `CPUWeight=20`, `Nice=10`; promtail gets
`128M`, `CPUWeight=10`, `Nice=15`. On a 982 MB machine whose actual job is
running Node-RED, monitoring must lose that contest rather than win it.

### Log labels are kept deliberately thin

Only `unit` and `level` are promoted from journal fields. `syslog_identifier`,
`_PID` and `_COMM` are left out: across a fleet of PLCs they multiply Loki
streams without making any query easier. Grep the line content instead.

Promtail also drops its own and the agent's log lines - otherwise a broken
uplink generates a retry line per attempt, to be shipped over the uplink that is
broken.

## Adding a site

`HOSTNAME` should be the PLC serial (`L527-sn326`), `SITE` the installation
(`fve-uničov`). Serials are unambiguous; site names are what you will actually
search for at 2am.
