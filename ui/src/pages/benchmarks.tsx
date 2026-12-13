import type { ColumnDef } from "@tanstack/react-table"
import { Gauge, Loader2, Play } from "lucide-react"
import { useCallback, useEffect, useState } from "react"

import { PageHeader, SectionHeader } from "@/components/common/page-header"
import { Field, Note, Panel } from "@/components/common/panel"
import { BenchCharts } from "@/components/bench/charts"
import { WithCluster } from "@/components/cluster/gates"
import { useCluster } from "@/components/cluster/provider"
import { ColumnHeader } from "@/components/data-table/column-header"
import { DataTable, facetFilter } from "@/components/data-table/data-table"
import { Button } from "@/components/ui/button"
import { Checkbox } from "@/components/ui/checkbox"
import { Input } from "@/components/ui/input"
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select"
import { Skeleton } from "@/components/ui/skeleton"
import { Switch } from "@/components/ui/switch"
import { api } from "@/lib/api"
import { DASH } from "@/lib/format"
import type { BenchRow, ClusterStatus } from "@/lib/types"
import { cn } from "@/lib/utils"

type Opt = { key: string; label: string; def: string; choices?: string[]; hint?: string }

const TOOLS: { id: string; title: string; about: string; opts: Opt[] }[] = [
  { id: "rados", title: "rados", about: "Object writes, then sequential and random reads.", opts: [
    { key: "type", label: "Test", def: "all", choices: ["all", "write", "seq", "rand"] },
    { key: "time", label: "Seconds per test", def: "60" },
    { key: "block-size", label: "Block size", def: "4M" },
    { key: "threads", label: "Threads", def: "16" },
  ] },
  { id: "rbd", title: "rbd", about: "Block I/O on an RBD image.", opts: [
    { key: "io-type", label: "I/O", def: "write", choices: ["write", "read", "readwrite"] },
    { key: "io-pattern", label: "Pattern", def: "rand", choices: ["rand", "seq"] },
    { key: "io-size", label: "I/O size", def: "4K" },
    { key: "io-total", label: "Total", def: "1G" },
    { key: "threads", label: "Threads", def: "16" },
    { key: "image-size", label: "Image size", def: "10G" },
  ] },
  { id: "fio", title: "fio", about: "fio with the rbd engine.", opts: [
    { key: "rw", label: "Workload", def: "randwrite", choices: ["randwrite", "randread", "write", "read", "randrw", "rw"] },
    { key: "bs", label: "Block size", def: "4k" },
    { key: "iodepth", label: "Queue depth", def: "32" },
    { key: "numjobs", label: "Jobs", def: "1" },
    { key: "time", label: "Seconds", def: "60" },
    { key: "size", label: "Image size", def: "10G" },
  ] },
  { id: "s3", title: "s3", about: "warp against every RGW.", opts: [
    { key: "op", label: "Operation", def: "put", choices: ["put", "get", "mixed", "delete", "list", "stat"] },
    { key: "obj-size", label: "Object size", def: "4MiB" },
    { key: "concurrent", label: "Concurrency", def: "16", hint: "Per client." },
    { key: "objects", label: "Objects", def: "500", hint: "Prepared first for get, mixed, delete, list, stat." },
    { key: "time", label: "Seconds", def: "60" },
  ] },
]

export function BenchmarksPage() {
  const { running } = useCluster()
  const [rows, setRows] = useState<BenchRow[] | null>(null)
  const [dir, setDir] = useState("")
  const [rowsErr, setRowsErr] = useState<string | null>(null)
  const load = useCallback(async () => {
    try {
      const r = await api<{ rows: BenchRow[]; results_dir: string }>("/api/bench/results")
      setRows(r.rows); setDir(r.results_dir); setRowsErr(null)
    } catch (e) { setRowsErr((e as Error).message) }
  }, [])
  useEffect(() => { void load() }, [load])
  // New results land when a benchmark ends.
  useEffect(() => { if (!running) void load() }, [running, load])

  return (
    <div className="flex flex-col gap-8">
      <PageHeader title="Benchmarks" description="Run benchmarks against the cluster, and compare every saved run." />
      <WithCluster loadingShape={<Skeleton className="h-72" />}>{(s) => <NewRun s={s} />}</WithCluster>
      <div className="flex flex-col gap-4">
        <SectionHeader title="Results" description={<>Every run, from <span className="font-mono break-all">{dir || "…"}/summary.tsv</span>. Kept when the cluster is purged.</>} />
        {rows === null
          ? (rowsErr ? <Note tone="warn">{rowsErr}</Note> : <Skeleton className="h-64" />)
          : <><BenchCharts rows={rows} /><Results rows={rows} /></>}
      </div>
    </div>
  )
}

function NewRun({ s }: { s: ClusterStatus }) {
  const { run, running } = useCluster()
  const [tool, setTool] = useState("rados")
  const [vals, setVals] = useState<Record<string, string>>({})
  const [clients, setClients] = useState<string[]>(s.hosts.map((h) => h.name))
  const [force, setForce] = useState(false)
  const [label, setLabel] = useState("")
  const [starting, setStarting] = useState(false)

  const t = TOOLS.find((x) => x.id === tool)!
  const multi = s.mode === "multi"
  const noRgw = tool === "s3" && s.s3_endpoints.length === 0
  const unhealthy = s.health !== "HEALTH_OK"
  const labelErr = label && !/^[A-Za-z0-9._:+-]{1,40}$/.test(label)

  const start = async () => {
    setStarting(true)
    const options: Record<string, string> = {}
    for (const o of t.opts) if (vals[`${tool}.${o.key}`]) options[o.key] = vals[`${tool}.${o.key}`]
    await run({ cmd: "bench", tool, options, clients: multi && clients.length < s.hosts.length ? clients : undefined, force, label: label || undefined })
    setStarting(false)
  }

  return (
      <Panel>
        <div className="flex flex-col gap-5">
          <SectionHeader title="New run" description={t.about} />
          <div role="radiogroup" aria-label="Tool" className="inline-flex w-fit flex-wrap gap-1 rounded-lg bg-muted/50 p-1">
            {TOOLS.map((x) => (
              <button key={x.id} type="button" role="radio" aria-checked={tool === x.id} onClick={() => setTool(x.id)}
                className={cn("h-7 rounded-md px-3 font-mono text-xs transition-colors", tool === x.id ? "bg-background text-foreground shadow-xs" : "text-muted-foreground hover:text-foreground")}>
                {x.title}
              </button>
            ))}
          </div>
          <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
            {t.opts.map((o) => {
              const k = `${tool}.${o.key}`, v = vals[k] ?? ""
              const set = (x: string) => setVals({ ...vals, [k]: x })
              return (
                <Field key={k} label={o.label} htmlFor={k} hint={o.hint}>
                  {o.choices ? (
                    <Select value={v || o.def} onValueChange={set}>
                      <SelectTrigger id={k} className="w-full font-mono text-xs"><SelectValue /></SelectTrigger>
                      <SelectContent>{o.choices.map((c) => <SelectItem key={c} value={c} className="font-mono text-xs">{c}</SelectItem>)}</SelectContent>
                    </Select>
                  ) : (
                    <Input id={k} value={v} onChange={(e) => set(e.target.value.trim())} placeholder={o.def} className="font-mono text-xs" />
                  )}
                </Field>
              )
            })}
            <Field label="Label" htmlFor="b-label" hint={labelErr ? <span className="text-destructive">Letters, digits and ._:+- only.</span> : "Optional. Tags the run in the results."}>
              <Input id="b-label" value={label} onChange={(e) => setLabel(e.target.value.trim())} placeholder="baseline" aria-invalid={!!labelErr} />
            </Field>
          </div>

          {multi && (
            <fieldset className="flex flex-col gap-2 border-t pt-4">
              <legend className="mb-2 text-xs text-muted-foreground">Clients</legend>
              <div className="flex flex-wrap gap-4">
                {s.hosts.map((h) => (
                  <label key={h.name} className="flex items-center gap-2 text-sm">
                    <Checkbox checked={clients.includes(h.name)} onCheckedChange={(c) => setClients(c ? [...clients, h.name] : clients.filter((x) => x !== h.name))} />
                    {h.name}
                  </label>
                ))}
              </div>
            </fieldset>
          )}

          <label className="flex items-center justify-between gap-3 border-t pt-4 text-sm">
            <span>Run even if the cluster isn't healthy<span className="block text-xs text-muted-foreground">Numbers from a degraded cluster aren't comparable; the result says so.</span></span>
            <Switch checked={force} onCheckedChange={setForce} aria-label="Run even if not healthy" />
          </label>
          {unhealthy && !force && <Note tone="warn">The cluster is {s.health}: the benchmark refuses to start unless you turn on the switch above.</Note>}
          {noRgw && <Note tone="warn">s3 needs an RGW, and this cluster runs none.</Note>}

          <div className="flex justify-end">
            <Button disabled={!!running || starting || noRgw || !!labelErr || (multi && clients.length === 0)} onClick={start}>
              {starting ? <Loader2 className="size-3.5 animate-spin" /> : <Play className="size-3.5" />}Start {tool} run
            </Button>
          </div>
        </div>
      </Panel>
  )
}

const num = (v: string) => (!v || v === "-" ? DASH : v)

function Results({ rows }: { rows: BenchRow[] }) {
  const columns: ColumnDef<BenchRow, unknown>[] = [
    { accessorKey: "time", header: ({ column }) => <ColumnHeader column={column} title="When" />,
      cell: ({ row }) => <span className="text-xs whitespace-nowrap text-muted-foreground" title={row.original.time}>{new Date(row.original.time).toLocaleString([], { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" })}</span> },
    { accessorKey: "test", header: ({ column }) => <ColumnHeader column={column} title="Test" />,
      cell: ({ row }) => <div className="min-w-0"><p className="text-sm font-medium">{row.original.test}</p><p className="max-w-60 truncate font-mono text-xs text-muted-foreground" title={row.original.params}>{row.original.params}</p></div> },
    { accessorKey: "tool", header: ({ column }) => <ColumnHeader column={column} title="Tool" />, filterFn: facetFilter, enableHiding: true,
      cell: ({ row }) => <span className="font-mono text-xs">{row.original.tool}</span> },
    { id: "mibs", accessorFn: (r) => Number(r.MiB_s) || 0, header: ({ column }) => <ColumnHeader column={column} title="MiB/s" />,
      cell: ({ row }) => <span className="font-mono text-xs">{num(row.original.MiB_s)}</span> },
    { id: "iops", accessorFn: (r) => Number(r.IOPS) || 0, header: ({ column }) => <ColumnHeader column={column} title="IOPS" />,
      cell: ({ row }) => <span className="font-mono text-xs">{num(row.original.IOPS)}</span> },
    { id: "lat", accessorFn: (r) => Number(r.avg_lat_ms) || 0, header: ({ column }) => <ColumnHeader column={column} title="Avg ms" />,
      cell: ({ row }) => <span className="font-mono text-xs">{num(row.original.avg_lat_ms)}</span> },
    { id: "p99", accessorFn: (r) => Number(r.p99_lat_ms) || 0, header: ({ column }) => <ColumnHeader column={column} title="p99 ms" />,
      cell: ({ row }) => <span className="font-mono text-xs">{num(row.original.p99_lat_ms)}</span> },
    { accessorKey: "release", header: ({ column }) => <ColumnHeader column={column} title="Release" />, filterFn: facetFilter },
    { accessorKey: "label", header: ({ column }) => <ColumnHeader column={column} title="Label" />,
      cell: ({ row }) => <span className="text-xs">{row.original.label === "-" ? "" : row.original.label}</span> },
  ]
  const opts = (k: keyof BenchRow) => [...new Set(rows.map((r) => r[k]))].map((v) => ({ label: v, value: v }))
  return (
    <DataTable data={rows} columns={columns} noun="result" pageSize={20}
      search={(r, q) => `${r.test} ${r.params} ${r.label} ${r.release}`.toLowerCase().includes(q)}
      facets={[{ column: "tool", title: "Tool", options: opts("tool") }, { column: "release", title: "Release", options: opts("release") }]}
      empty={<span className="inline-flex items-center gap-2"><Gauge className="size-4" />{rows.length ? "No results match. Clear the search or a filter." : "No benchmark has run yet. Start one above."}</span>} />
  )
}
