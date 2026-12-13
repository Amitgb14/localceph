import { Copy, Database, Eye, EyeOff, HardDrive, Layers, MoreHorizontal, Network, ShieldCheck } from "lucide-react"
import { useState } from "react"
import { toast } from "sonner"

import { ConfirmDialog } from "@/components/common/confirm-dialog"
import { MetricTile } from "@/components/common/metric-tile"
import { PageHeader, SectionHeader } from "@/components/common/page-header"
import { MiniTable, Note, Panel } from "@/components/common/panel"
import { StatusBadge } from "@/components/common/status-badge"
import { WithCluster } from "@/components/cluster/gates"
import { jobOutcome, useCluster } from "@/components/cluster/provider"
import { Button } from "@/components/ui/button"
import { DropdownMenu, DropdownMenuContent, DropdownMenuItem, DropdownMenuSeparator, DropdownMenuTrigger } from "@/components/ui/dropdown-menu"
import { bytes, bytesText, healthBadge, hostRoles, pgSummary } from "@/lib/ceph"
import { ago, pluralize } from "@/lib/format"
import { href } from "@/lib/router"
import type { ClusterStatus } from "@/lib/types"

export function OverviewPage() {
  return <WithCluster>{(s) => <Overview s={s} />}</WithCluster>
}

function Overview({ s }: { s: ClusterStatus }) {
  const { run, running, jobs, openJob } = useCluster()
  const [purge, setPurge] = useState(false)
  const c = s.ceph
  const hb = healthBadge(s.health)
  const pg = pgSummary(c)
  const used = c?.pgmap?.bytes_used, total = c?.pgmap?.bytes_total
  const pct = used != null && total ? Math.round((used / total) * 100) : null
  const release = (s.image.split(":").pop() ?? "").replace(/^v/, "")
  const checks = Object.entries(c?.health.checks ?? {})
  const busy = !!running

  return (
    <div className="flex flex-col gap-8">
      <PageHeader
        title={<span className="flex items-center gap-3">Overview <StatusBadge outcome={hb.outcome} label={hb.label} /></span>}
        description={<>
          Ceph {c?.monmap?.min_mon_release_name ?? ""} <span className="font-mono text-xs">{release}</span> · {s.mode === "multi" ? `${s.hosts.length} hosts` : "one host"} · profile {s.profile} · fsid <span className="font-mono text-xs">{s.fsid.slice(0, 8)}</span>
        </>}
        actions={<>
          <Button size="sm" variant="outline" disabled={busy} onClick={() => run({ cmd: "check" })}><ShieldCheck className="size-3.5" />Run check</Button>
          <DropdownMenu>
            <DropdownMenuTrigger asChild><Button size="sm" variant="outline" aria-label="More actions"><MoreHorizontal className="size-3.5" /></Button></DropdownMenuTrigger>
            <DropdownMenuContent align="end">
              <DropdownMenuItem disabled={busy} onSelect={() => run({ cmd: "up" })}>Start or repair (up)</DropdownMenuItem>
              <DropdownMenuItem disabled={busy} onSelect={() => run({ cmd: "wait" })}>Wait for HEALTH_OK</DropdownMenuItem>
              <DropdownMenuItem disabled={busy} onSelect={() => run({ cmd: "collect" })}>Collect bug report</DropdownMenuItem>
              <DropdownMenuSeparator />
              <DropdownMenuItem disabled={busy} onSelect={() => run({ cmd: "down" })}>Stop cluster (keep data)</DropdownMenuItem>
              <DropdownMenuItem disabled={busy} variant="destructive" onSelect={() => setPurge(true)}>Purge…</DropdownMenuItem>
            </DropdownMenuContent>
          </DropdownMenu>
        </>}
      />

      {(s.pending.added.length > 0 || s.pending.grown.length > 0) && (
        <Note tone="warn">The config adds {[...s.pending.added, ...s.pending.grown].join(", ")}, not applied yet. <a className="underline" href={href("/hosts")}>Review on Hosts</a>.</Note>
      )}
      {s.pending.removed.length > 0 && (
        <Note tone="warn">{s.pending.removed.join(", ")} left the config but is still part of the cluster. <a className="underline" href={href("/hosts")}>Remove it on Hosts</a>.</Note>
      )}
      {checks.length > 0 && (
        <div className="flex flex-col gap-2">
          {checks.map(([k, v]) => <Note key={k} tone="warn"><span className="font-mono">{k}</span>: {v.summary.message}</Note>)}
        </div>
      )}

      <div className="grid gap-3 sm:grid-cols-2 xl:grid-cols-4">
        <MetricTile label="Monitors" icon={Network} value={c ? `${c.quorum_names?.length ?? 0} / ${c.monmap?.num_mons ?? "?"}` : null}
          absentReason="No monitor answers" footer={c?.quorum_names?.length ? `in quorum: ${c.quorum_names.join(", ")}` : "no quorum"} />
        <MetricTile label="OSDs up" icon={HardDrive} value={c?.osdmap ? `${c.osdmap.num_up_osds} / ${c.osdmap.num_osds}` : null}
          absentReason="No monitor answers" footer={c?.osdmap ? `${c.osdmap.num_in_osds} in · ${pluralize(s.hosts.filter((h) => h.osd > 0).length, "host")} with OSDs` : undefined} />
        <MetricTile label="Capacity used" icon={Database} value={pct} unit="%" absentReason="No data yet"
          footer={used != null ? `${bytesText(used)} of ${bytesText(total)}` : undefined} />
        <MetricTile label="Placement groups" icon={Layers} value={pg ? `${pg.clean} / ${pg.total}` : null} absentReason="No data yet"
          footer={pg ? (pg.other.length ? pg.other.map((o) => `${o.count} ${o.state_name}`).join(", ") : "all active+clean") : undefined} />
      </div>

      <div className="grid gap-6 lg:grid-cols-[minmax(0,2fr)_minmax(0,1fr)]">
        <div className="flex min-w-0 flex-col gap-3">
          <SectionHeader title="Hosts" description="Where the daemons run." actions={<Button size="sm" variant="ghost" asChild><a href={href("/hosts")}>Manage</a></Button>} />
          <MiniTable head={["Host", "Address", "Daemons", "State"]} empty="No hosts."
              rows={s.hosts.map((h) => {
                const up = h.daemons.filter((d) => d.state === "running").length
                return [
                  <span className="font-medium">{h.name}</span>,
                  <span className="font-mono text-xs">{h.addr}</span>,
                  <span className="text-xs text-muted-foreground">{hostRoles(h)}</span>,
                  !h.reachable ? <StatusBadge outcome="down" size="sm" />
                    : up === h.daemons.length ? <StatusBadge outcome="healthy" label={`${up} running`} size="sm" />
                      : <StatusBadge outcome="warn" label={`${up} of ${h.daemons.length} running`} size="sm" />,
                ]
              })} />
          <Throughput s={s} />
        </div>
        <div className="flex min-w-0 flex-col gap-6">
          <S3Panel s={s} />
          <div className="flex flex-col gap-3">
            <SectionHeader title="Recent commands" actions={<Button size="sm" variant="ghost" asChild><a href={href("/activity")}>All</a></Button>} />
            {jobs.length === 0 ? <p className="text-sm text-muted-foreground">Nothing run from here yet.</p> : (
              <ul className="flex flex-col gap-1">
                {jobs.slice(0, 5).map((j) => (
                  <li key={j.id}>
                    <button type="button" onClick={() => openJob(j.id)} className="flex w-full items-center justify-between gap-3 rounded-md px-2 py-1.5 text-left text-sm transition-colors hover:bg-muted/50">
                      <span className="truncate">{j.title}</span>
                      <span className="flex shrink-0 items-center gap-2"><span className="text-xs text-muted-foreground">{ago(j.started)}</span><StatusBadge outcome={jobOutcome(j.state)} size="sm" /></span>
                    </button>
                  </li>
                ))}
              </ul>
            )}
          </div>
        </div>
      </div>

      <ConfirmDialog open={purge} onOpenChange={setPurge} destructive action="Purge cluster" typeToConfirm="purge"
        title="Purge the cluster?"
        description={<>Deletes every daemon and all data{s.mode === "multi" ? ` on all ${s.hosts.length} hosts` : ""}, and erases any disks listed in osd_devices. This can't be undone.</>}
        onConfirm={() => run({ cmd: "purge" })} />
    </div>
  )
}

function Throughput({ s }: { s: ClusterStatus }) {
  const p = s.ceph?.pgmap
  if (!p) return null
  const rd = bytes(p.read_bytes_sec ?? 0), wr = bytes(p.write_bytes_sec ?? 0)
  return (
    <p className="flex flex-wrap gap-x-6 gap-y-1 px-1 text-xs text-muted-foreground">
      <span>Client read <span className="font-mono text-foreground">{rd?.value} {rd?.unit}/s</span></span>
      <span>write <span className="font-mono text-foreground">{wr?.value} {wr?.unit}/s</span></span>
      <span>{(p.read_op_per_sec ?? 0) + (p.write_op_per_sec ?? 0)} op/s</span>
      {p.num_objects != null && <span>{p.num_objects.toLocaleString()} objects in {p.num_pools} pools</span>}
    </p>
  )
}

function S3Panel({ s }: { s: ClusterStatus }) {
  const [show, setShow] = useState(false)
  if (!s.s3 || s.s3_endpoints.length === 0) {
    return (
      <Panel>
        <SectionHeader title="S3" description="No RGW runs. Set rgw in per_host (or RGW=1), then run up." />
      </Panel>
    )
  }
  const copy = async (text: string, what: string) => {
    try { await navigator.clipboard.writeText(text); toast.success(`${what} copied`) }
    catch { toast.error("The browser didn't allow copying.") }
  }
  const env = `export AWS_ACCESS_KEY_ID=${s.s3.access_key}\nexport AWS_SECRET_ACCESS_KEY=${s.s3.secret_key}\nexport AWS_ENDPOINT_URL=${s.s3_endpoints[0]}\nexport AWS_DEFAULT_REGION=default`
  return (
    <Panel>
      <div className="flex flex-col gap-3">
        <SectionHeader title="S3" description={`user ${s.s3.user}`}
          actions={<Button size="sm" variant="outline" onClick={() => copy(env, "Environment")}><Copy className="size-3.5" />Copy env</Button>} />
        <ul className="flex flex-col gap-1 font-mono text-xs">
          {s.s3_endpoints.map((e) => <li key={e} className="truncate">{e}</li>)}
        </ul>
        <dl className="grid grid-cols-[auto_minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1.5 border-t pt-3 text-xs">
          <dt className="text-muted-foreground">Access key</dt>
          <dd className="truncate font-mono">{s.s3.access_key}</dd>
          <dd><Button size="icon" variant="ghost" className="size-7" aria-label="Copy access key" onClick={() => copy(s.s3!.access_key, "Access key")}><Copy className="size-3.5" /></Button></dd>
          <dt className="text-muted-foreground">Secret key</dt>
          <dd className="truncate font-mono">{show ? s.s3.secret_key : "•".repeat(16)}</dd>
          <dd className="flex">
            <Button size="icon" variant="ghost" className="size-7" aria-label={show ? "Hide secret key" : "Show secret key"} onClick={() => setShow(!show)}>{show ? <EyeOff className="size-3.5" /> : <Eye className="size-3.5" />}</Button>
            <Button size="icon" variant="ghost" className="size-7" aria-label="Copy secret key" onClick={() => copy(s.s3!.secret_key, "Secret key")}><Copy className="size-3.5" /></Button>
          </dd>
        </dl>
      </div>
    </Panel>
  )
}
