import type { ColumnDef } from "@tanstack/react-table"
import { Boxes, FileText, MoreHorizontal, Play, RotateCw, Square, Zap } from "lucide-react"
import { useState } from "react"

import { ConfirmDialog } from "@/components/common/confirm-dialog"
import { PageHeader, SectionHeader } from "@/components/common/page-header"
import { Panel } from "@/components/common/panel"
import { StatusBadge } from "@/components/common/status-badge"
import { WithCluster } from "@/components/cluster/gates"
import { useCluster } from "@/components/cluster/provider"
import { ColumnHeader } from "@/components/data-table/column-header"
import { DataTable, facetFilter } from "@/components/data-table/data-table"
import { Button } from "@/components/ui/button"
import { DropdownMenu, DropdownMenuContent, DropdownMenuItem, DropdownMenuSeparator, DropdownMenuTrigger } from "@/components/ui/dropdown-menu"
import { allDaemons, daemonLabel, daemonOutcome, daemonSort } from "@/lib/ceph"
import { href } from "@/lib/router"
import type { ClusterStatus, Daemon, JobRequest } from "@/lib/types"

type Act = "stop" | "kill" | "start" | "restart"

export function DaemonsPage() {
  return <WithCluster>{(s) => <Daemons s={s} />}</WithCluster>
}

function Daemons({ s }: { s: ClusterStatus }) {
  const { run, running } = useCluster()
  const [ask, setAsk] = useState<{ act: Act; targets: string[]; what: string } | null>(null)
  const busy = !!running
  const multi = s.mode === "multi"
  const rows = allDaemons(s).sort(daemonSort)
  const stopped = rows.filter((d) => d.state !== "running")

  // start/restart wait until the daemon is back; stop/kill return at once.
  const act = (a: Act, targets: string[]) => run({ cmd: a, targets, wait: a === "start" || a === "restart" } as JobRequest)
  const risky = (a: Act, targets: string[], what: string) => (a === "kill" || a === "stop" ? setAsk({ act: a, targets, what }) : void act(a, targets))

  const columns: ColumnDef<Daemon, unknown>[] = [
    { accessorKey: "name", header: ({ column }) => <ColumnHeader column={column} title="Daemon" />,
      cell: ({ row }) => <span className="font-mono text-sm">{row.original.name}</span> },
    { accessorKey: "type", header: ({ column }) => <ColumnHeader column={column} title="Type" />, filterFn: facetFilter,
      cell: ({ row }) => <span className="text-xs uppercase text-muted-foreground">{row.original.type}</span> },
    ...(multi ? [{ accessorKey: "host", header: ({ column }) => <ColumnHeader column={column} title="Host" />, filterFn: facetFilter } as ColumnDef<Daemon, unknown>] : []),
    { accessorKey: "state", header: ({ column }) => <ColumnHeader column={column} title="State" />, filterFn: facetFilter,
      cell: ({ row }) => <StatusBadge outcome={daemonOutcome(row.original.state)} label={daemonLabel(row.original.state)} size="sm" /> },
    { id: "actions", header: () => <span className="sr-only">Actions</span>, enableHiding: false,
      cell: ({ row }) => {
        const d = row.original, on = d.state === "running"
        return (
          <div className="flex justify-end gap-1">
            {on ? (
              <Button size="sm" variant="outline" className="h-7" disabled={busy} onClick={() => risky("kill", [d.name], d.name)}><Zap className="size-3.5" />Kill</Button>
            ) : (
              <Button size="sm" variant="outline" className="h-7" disabled={busy} onClick={() => act("start", [d.name])}><Play className="size-3.5" />Start</Button>
            )}
            <DropdownMenu>
              <DropdownMenuTrigger asChild><Button size="icon" variant="ghost" className="size-7" aria-label={`More for ${d.name}`}><MoreHorizontal className="size-3.5" /></Button></DropdownMenuTrigger>
              <DropdownMenuContent align="end">
                <DropdownMenuItem disabled={busy} onSelect={() => act("restart", [d.name])}><RotateCw />Restart</DropdownMenuItem>
                <DropdownMenuItem disabled={busy || !on} onSelect={() => risky("stop", [d.name], d.name)}><Square />Stop gracefully</DropdownMenuItem>
                <DropdownMenuSeparator />
                <DropdownMenuItem asChild><a href={href(`/logs?daemon=${encodeURIComponent(d.name)}`)}><FileText />Show log</a></DropdownMenuItem>
              </DropdownMenuContent>
            </DropdownMenu>
          </div>
        )
      } },
  ]

  const opts = (k: keyof Daemon) => [...new Set(rows.map((r) => String(r[k] ?? "")))].map((v) => ({ label: k === "state" ? daemonLabel(v) : v, value: v }))

  return (
    <div className="flex flex-col gap-6">
      <PageHeader title="Daemons" description="Every Ceph daemon, where it runs and whether it is up. Kill or stop them to test how the cluster copes."
        actions={stopped.length > 0 && <Button size="sm" disabled={busy} onClick={() => act("start", stopped.map((d) => d.name))}><Play className="size-3.5" />Start {stopped.length} stopped</Button>} />

      {multi && (
        <Panel>
          <div className="flex flex-col gap-3">
            <SectionHeader title="Fail a whole host" description="Every daemon on it at once, as if the machine lost power (kill) or shut down (stop)." />
            <div className="flex flex-wrap gap-2">
              {s.hosts.map((h) => {
                const up = h.daemons.some((d) => d.state === "running")
                return (
                  <div key={h.name} className="flex items-center gap-1 rounded-md border py-1 pr-1 pl-3">
                    <span className="mr-1 text-sm font-medium">{h.name}</span>
                    {up ? <>
                      <Button size="sm" variant="ghost" className="h-7" disabled={busy || !h.reachable} onClick={() => risky("kill", [`host:${h.name}`], `every daemon on ${h.name}`)}><Zap className="size-3.5" />Kill</Button>
                      <Button size="sm" variant="ghost" className="h-7" disabled={busy || !h.reachable} onClick={() => risky("stop", [`host:${h.name}`], `every daemon on ${h.name}`)}><Square className="size-3.5" />Stop</Button>
                    </> : (
                      <Button size="sm" variant="ghost" className="h-7" disabled={busy || !h.reachable} onClick={() => act("start", [`host:${h.name}`])}><Play className="size-3.5" />Start</Button>
                    )}
                  </div>
                )
              })}
            </div>
          </div>
        </Panel>
      )}

      <DataTable data={rows} columns={columns} noun="daemon" pageSize={50}
        search={(r, q) => `${r.name} ${r.host ?? ""} ${r.type}`.toLowerCase().includes(q)}
        facets={[{ column: "type", title: "Type", options: opts("type") }, ...(multi ? [{ column: "host", title: "Host", options: opts("host") }] : []), { column: "state", title: "State", options: opts("state") }]}
        empty={<span className="inline-flex items-center gap-2"><Boxes className="size-4" />No daemons match. Clear the search or a filter.</span>} />

      {ask && (
        <ConfirmDialog open onOpenChange={(o) => !o && setAsk(null)} destructive={ask.act === "kill"}
          action={ask.act === "kill" ? "Kill" : "Stop"}
          title={<>{ask.act === "kill" ? "Kill" : "Stop"} <span className="font-mono">{ask.what}</span>?</>}
          description={ask.act === "kill"
            ? "Killed without warning (SIGKILL), like a crash. Ceph notices within about 20 seconds; data stays on disk, and Start brings it back."
            : "Stopped cleanly. Data stays on disk, and Start brings it back."}
          onConfirm={() => act(ask.act, ask.targets)} />
      )}
    </div>
  )
}
