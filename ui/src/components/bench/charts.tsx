import { ChevronDown } from "lucide-react"
import { useEffect, useMemo, useState, type ReactNode } from "react"
import { Bar, BarChart, CartesianGrid, LabelList, Line, LineChart, Tooltip, XAxis, YAxis } from "recharts"
import { ResponsiveContainer } from "recharts"

import { Note, Panel } from "@/components/common/panel"
import { SectionHeader } from "@/components/common/page-header"
import { Button } from "@/components/ui/button"
import { Checkbox } from "@/components/ui/checkbox"
import { Popover, PopoverContent, PopoverTrigger } from "@/components/ui/popover"
import type { BenchRow } from "@/lib/types"
import { cn } from "@/lib/utils"

/* Benchmark charts. Colour rules (dataviz skill):
 * - categorical slots --chart-1…8 in fixed order, validated in both themes
 *   (light: 3 slots under 3:1 against the card, so bars carry a value at the tip
 *   and the results table below is the table view);
 * - a run keeps its slot while it stays picked: removing one never repaints the rest;
 * - text never wears a series colour; marks carry it, text uses text tokens;
 * - one axis per chart; latency and throughput are never on the same plot. */

type MetricId = "MiB_s" | "IOPS" | "avg_lat_ms" | "p99_lat_ms"
const METRICS: { id: MetricId; label: string; unit: string; better: "higher" | "lower" }[] = [
  { id: "MiB_s", label: "Throughput", unit: "MiB/s", better: "higher" },
  { id: "IOPS", label: "IOPS", unit: "ops/s", better: "higher" },
  { id: "avg_lat_ms", label: "Avg latency", unit: "ms", better: "lower" },
  { id: "p99_lat_ms", label: "p99 latency", unit: "ms", better: "lower" },
]
const MAX_RUNS = 5
const TREND_RUNS = 20
const slotColor = (slot: number) => `var(--chart-${(slot % 8) + 1})`

interface Run {
  id: string; tool: string; time: Date; label: string; release: string
  osds: string; backing: string; pool_size: string
  tests: Map<string, BenchRow>
}

const value = (r: BenchRow | undefined, m: MetricId): number | null => {
  if (!r) return null
  const v = r[m]
  if (!v || v === "-") return null
  const n = Number(v)
  return Number.isFinite(n) ? n : null
}
export const fmt = (n: number | null | undefined) => {
  if (n === null || n === undefined) return "—"
  const a = Math.abs(n)
  return n.toLocaleString(undefined, { maximumFractionDigits: a >= 100 ? 0 : a >= 10 ? 1 : 2 })
}
/** Round ticks from 0: steps of 1, 2, 2.5 or 5 × 10^k. */
function niceTicks(max: number, count: number): number[] {
  if (!(max > 0)) return [0, 1]
  const raw = max / count
  const mag = 10 ** Math.floor(Math.log10(raw))
  const norm = raw / mag
  const step = (norm <= 1 ? 1 : norm <= 2 ? 2 : norm <= 2.5 ? 2.5 : norm <= 5 ? 5 : 10) * mag
  const n = Math.ceil(max / step - 1e-9)
  return Array.from({ length: n + 1 }, (_, i) => +(i * step).toPrecision(12))
}
function useNarrow() {
  const q = "(max-width: 640px)"
  const [narrow, setNarrow] = useState(() => window.matchMedia(q).matches)
  useEffect(() => {
    const m = window.matchMedia(q)
    const f = () => setNarrow(m.matches)
    m.addEventListener("change", f)
    return () => m.removeEventListener("change", f)
  }, [])
  return narrow
}
const tick = (n: number) => (Math.abs(n) >= 10_000 ? `${fmt(n / 1000)}K` : fmt(n))
const when = (d: Date) => d.toLocaleString([], { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" })
const runName = (r: Run) => [r.label !== "-" ? r.label : null, r.release, when(r.time)].filter(Boolean).join(" · ")

/** Group result rows into runs (one `localceph.sh bench` = one batch), oldest first. */
function toRuns(rows: BenchRow[]): Run[] {
  const by = new Map<string, Run>()
  for (const r of [...rows].reverse()) { // rows come newest first
    const id = `${r.tool}/${r.batch}`
    let run = by.get(id)
    if (!run) {
      run = { id, tool: r.tool, time: new Date(r.time), label: r.label, release: r.release, osds: r.osds, backing: r.backing, pool_size: r.pool_size, tests: new Map() }
      by.set(id, run)
    }
    run.tests.set(r.test, r) // the last row of a test wins (the all-clients total)
  }
  return [...by.values()].sort((a, b) => a.time.getTime() - b.time.getTime())
}

export function BenchCharts({ rows }: { rows: BenchRow[] }) {
  const runs = useMemo(() => toRuns(rows), [rows])
  const tools = useMemo(() => [...new Set(runs.map((r) => r.tool))], [runs])
  const [tool, setTool] = useState<string>("")
  const [metric, setMetric] = useState<MetricId>("MiB_s")
  // Picked run id → colour slot. Slots stay put while a run stays picked.
  const [picked, setPicked] = useState<Record<string, number>>({})

  const activeTool = tools.includes(tool) ? tool : (runs.at(-1)?.tool ?? "")
  const toolRuns = useMemo(() => runs.filter((r) => r.tool === activeTool), [runs, activeTool])

  // A new tool (or the first load): the latest three runs.
  useEffect(() => {
    const last = toolRuns.slice(-3)
    setPicked(Object.fromEntries(last.map((r, i) => [r.id, i])))
  }, [activeTool, toolRuns.length]) // eslint-disable-line react-hooks/exhaustive-deps

  const tests = useMemo(() => {
    const seen: string[] = []
    for (const r of toolRuns) for (const t of r.tests.keys()) if (!seen.includes(t)) seen.push(t)
    return seen
  }, [toolRuns])

  if (!runs.length) return null
  const m = METRICS.find((x) => x.id === metric)!
  const selected = toolRuns.filter((r) => r.id in picked).sort((a, b) => picked[a.id] - picked[b.id])

  const toggle = (id: string) => setPicked((p) => {
    if (id in p) { const { [id]: _, ...rest } = p; void _; return rest }
    if (Object.keys(p).length >= MAX_RUNS) return p
    const used = new Set(Object.values(p))
    let slot = 0
    while (used.has(slot)) slot++
    return { ...p, [id]: slot }
  })

  return (
    <div className="flex flex-col gap-4">
      {/* Filters: one row, above everything they scope. */}
      <div className="flex flex-wrap items-center gap-2">
        <Segmented label="Tool" value={activeTool} onChange={setTool} options={tools.map((t) => ({ id: t, label: t }))} mono />
        <Segmented label="Metric" value={metric} onChange={(v) => setMetric(v as MetricId)} options={METRICS.map((x) => ({ id: x.id, label: x.label }))} />
        <Popover>
          <PopoverTrigger asChild>
            <Button variant="outline" size="sm" className="h-8">
              Runs: {selected.length} of {toolRuns.length}<ChevronDown className="size-3.5 opacity-60" />
            </Button>
          </PopoverTrigger>
          <PopoverContent align="start" className="w-80 p-1">
            <p className="px-2 py-1.5 text-xs text-muted-foreground">Compare up to {MAX_RUNS} {activeTool} runs</p>
            <div className="max-h-72 overflow-y-auto">
              {[...toolRuns].reverse().map((r) => {
                const on = r.id in picked
                const full = !on && selected.length >= MAX_RUNS
                return (
                  <label key={r.id} className={cn("flex cursor-pointer items-start gap-2 rounded-md px-2 py-1.5 hover:bg-muted/50", full && "cursor-not-allowed opacity-50")}>
                    <Checkbox checked={on} disabled={full} onCheckedChange={() => toggle(r.id)} className="mt-0.5" />
                    {on ? <span className="mt-1 size-2.5 shrink-0 rounded-[2px]" style={{ background: slotColor(picked[r.id]) }} aria-hidden /> : <span className="mt-1 size-2.5 shrink-0" />}
                    <span className="min-w-0 text-sm">
                      <span className="block truncate">{runName(r)}</span>
                      <span className="block truncate font-mono text-xs text-muted-foreground">{paramsOf(r)}</span>
                    </span>
                  </label>
                )
              })}
            </div>
          </PopoverContent>
        </Popover>
      </div>

      <Panel>
        <div className="flex flex-col gap-4">
          <SectionHeader title={`${m.label} by test`} description={`${m.unit}, ${m.better} is better. Each colour is one run.`} />
          {selected.length === 0 ? (
            <p className="py-8 text-center text-sm text-muted-foreground">Pick runs to compare from Runs above.</p>
          ) : (
            <CompareChart runs={selected} slots={picked} tests={tests} metric={m} />
          )}
          <SettingsDiffer runs={selected} />
        </div>
      </Panel>

      {toolRuns.length >= 2 && (
        <Panel>
          <div className="flex flex-col gap-4">
            <SectionHeader title={`${m.label} over time`}
              description={`Every ${activeTool} run${toolRuns.length > TREND_RUNS ? `, the last ${TREND_RUNS}` : ""}, oldest first. ${m.unit}, ${m.better} is better.`} />
            <TrendChart runs={toolRuns.slice(-TREND_RUNS)} tests={tests} metric={m} />
          </div>
        </Panel>
      )}
    </div>
  )
}

const paramsOf = (r: Run) => [...new Set([...r.tests.values()].map((t) => t.params))].join("; ")

/* ------------------------------------------------------------ compare */

function CompareChart({ runs, slots, tests, metric }: { runs: Run[]; slots: Record<string, number>; tests: string[]; metric: (typeof METRICS)[number] }) {
  const shown = tests.filter((t) => runs.some((r) => r.tests.has(t)))
  const data = shown.map((t) => Object.fromEntries([["test", t], ...runs.map((r) => [r.id, value(r.tests.get(t), metric.id)])]))
  const any = data.some((d) => runs.some((r) => d[r.id] !== null))
  if (!any) return <Note tone="warn">These runs have no {metric.label.toLowerCase()}: the tool doesn't report it. Pick another metric.</Note>
  if (runs.length === 1 && shown.length === 1) {
    // One number is a figure, not a one-bar chart.
    const v = value(runs[0].tests.get(shown[0]), metric.id)
    return (
      <div className="flex flex-col gap-1 py-2">
        <p className="text-xs text-muted-foreground">{shown[0]} · {runName(runs[0])}</p>
        <p className="text-4xl font-semibold tracking-tight">{fmt(v)} <span className="text-base font-normal text-muted-foreground">{metric.unit}</span></p>
        <p className="text-xs text-muted-foreground">One result so far. Run it again after a change to compare.</p>
      </div>
    )
  }

  const narrow = useNarrow()
  const max = Math.max(...data.flatMap((d) => runs.map((r) => (d[r.id] as number | null) ?? 0)))
  const ticks = niceTicks(max, narrow ? 2 : 4)
  const bar = 16
  const height = shown.length * (runs.length * (bar + 2) + 26) + 36
  return (
    <div className="flex flex-col gap-3">
      <Legend items={runs.map((r) => ({ key: r.id, color: slotColor(slots[r.id]), name: runName(r), shape: "rect" }))} />
      <div style={{ height }} role="img" aria-label={`${metric.label} by test for ${runs.length} runs; values are in the results table below`}>
        <ResponsiveContainer width="100%" height="100%">
          <BarChart data={data} layout="vertical" margin={{ top: 0, right: narrow ? 44 : 56, bottom: 0, left: 0 }} barGap={2} barCategoryGap={12}>
            <CartesianGrid horizontal={false} stroke="var(--border)" strokeWidth={1} />
            <XAxis type="number" ticks={ticks} domain={[0, ticks.at(-1)!]} tickFormatter={tick} tickLine={false} axisLine={false} tick={{ fill: "var(--muted-foreground)", fontSize: 11 }} />
            <YAxis type="category" dataKey="test" width={narrow ? 84 : 118} tickLine={false} axisLine={false} tick={{ fill: "var(--foreground)", fontSize: 12 }} />
            <Tooltip cursor={{ fill: "var(--muted)", opacity: 0.5, stroke: "none" }} isAnimationActive={false}
              content={({ active, label }) => active ? (
                <TipBox title={String(label)}>
                  {runs.map((r) => (
                    <TipRow key={r.id} color={slotColor(slots[r.id])} value={fmt(value(r.tests.get(String(label)), metric.id))} unit={metric.unit}
                      name={runName(r)} note={r.tests.get(String(label))?.params} />
                  ))}
                </TipBox>
              ) : null} />
            {runs.map((r) => (
              <Bar key={r.id} dataKey={r.id} fill={slotColor(slots[r.id])} radius={[0, 4, 4, 0]} maxBarSize={bar} isAnimationActive={false}>
                <LabelList dataKey={r.id} position="right" offset={6} formatter={(v: unknown) => (v === null || v === undefined ? "" : fmt(Number(v)))}
                  style={{ fill: "var(--muted-foreground)", fontSize: 11, fontVariantNumeric: "tabular-nums" }} />
              </Bar>
            ))}
          </BarChart>
        </ResponsiveContainer>
      </div>
    </div>
  )
}

/** Numbers from different settings aren't comparable: say which differ. */
function SettingsDiffer({ runs }: { runs: Run[] }) {
  if (runs.length < 2) return null
  const diffs: string[] = []
  const distinct = (f: (r: Run) => string) => new Set(runs.map(f)).size > 1
  if (distinct(paramsOf)) diffs.push("test settings (see Runs)")
  if (distinct((r) => r.osds)) diffs.push(`OSD count (${[...new Set(runs.map((r) => r.osds))].join(" vs ")})`)
  if (distinct((r) => r.backing)) diffs.push(`OSD storage (${[...new Set(runs.map((r) => r.backing))].join(" vs ")})`)
  if (distinct((r) => r.pool_size)) diffs.push(`copies per object (${[...new Set(runs.map((r) => r.pool_size))].join(" vs ")})`)
  if (!diffs.length) return null
  return <Note tone="warn">These runs differ in {diffs.join(", ")}, so the bars don't compare like with like.</Note>
}

/* -------------------------------------------------------------- trend */

function TrendChart({ runs, tests, metric }: { runs: Run[]; tests: string[]; metric: (typeof METRICS)[number] }) {
  const series = tests.filter((t) => runs.some((r) => value(r.tests.get(t), metric.id) !== null))
  if (!series.length) return <Note tone="warn">These runs have no {metric.label.toLowerCase()}. Pick another metric.</Note>
  const colorOf = (t: string) => slotColor(tests.indexOf(t)) // a test keeps its colour whatever the metric
  const data = runs.map((r, i) => ({ i, run: r, ...Object.fromEntries(series.map((t) => [t, value(r.tests.get(t), metric.id)])) }))
  const max = Math.max(...runs.flatMap((r) => series.map((t) => value(r.tests.get(t), metric.id) ?? 0)))
  const ticks = niceTicks(max, 4)

  return (
    <div className="flex flex-col gap-3">
      {series.length > 1 && <Legend items={series.map((t) => ({ key: t, color: colorOf(t), name: t, shape: "line" }))} />}
      <div className="h-64" role="img" aria-label={`${metric.label} over ${runs.length} runs; values are in the results table below`}>
        <ResponsiveContainer width="100%" height="100%">
          <LineChart data={data} margin={{ top: 8, right: 16, bottom: 0, left: 0 }}>
            <CartesianGrid vertical={false} stroke="var(--border)" strokeWidth={1} />
            <XAxis dataKey="i" tickLine={false} axisLine={{ stroke: "var(--border)" }} interval="preserveStartEnd" minTickGap={24}
              tickFormatter={(i: number) => runs[i] ? runs[i].time.toLocaleDateString([], { month: "short", day: "numeric" }) : ""}
              tick={{ fill: "var(--muted-foreground)", fontSize: 11 }} />
            <YAxis ticks={ticks} domain={[0, ticks.at(-1)!]} tickFormatter={tick} tickLine={false} axisLine={false} width={48} tick={{ fill: "var(--muted-foreground)", fontSize: 11 }} />
            <Tooltip cursor={{ stroke: "var(--muted-foreground)", strokeWidth: 1 }} isAnimationActive={false}
              content={({ active, label }) => {
                const r = active ? runs[Number(label)] : undefined
                return r ? (
                  <TipBox title={runName(r)} note={paramsOf(r)}>
                    {series.map((t) => <TipRow key={t} color={colorOf(t)} value={fmt(value(r.tests.get(t), metric.id))} unit={metric.unit} name={t} />)}
                  </TipBox>
                ) : null
              }} />
            {series.map((t) => (
              <Line key={t} dataKey={t} type="linear" stroke={colorOf(t)} strokeWidth={2} strokeLinecap="round" strokeLinejoin="round"
                connectNulls={false} isAnimationActive={false}
                dot={{ r: 4, fill: colorOf(t), stroke: "var(--card)", strokeWidth: 2 }}
                activeDot={{ r: 5, fill: colorOf(t), stroke: "var(--card)", strokeWidth: 2 }} />
            ))}
          </LineChart>
        </ResponsiveContainer>
      </div>
    </div>
  )
}

/* ------------------------------------------------------------ pieces */

function Legend({ items }: { items: { key: string; color: string; name: string; shape: "rect" | "line" }[] }) {
  return (
    <ul className="flex flex-wrap gap-x-4 gap-y-1.5" aria-label="Legend">
      {items.map((it) => (
        <li key={it.key} className="flex min-w-0 items-center gap-1.5 text-xs text-muted-foreground">
          {it.shape === "rect"
            ? <span className="size-2.5 shrink-0 rounded-[2px]" style={{ background: it.color }} aria-hidden />
            : <span className="h-0.5 w-3 shrink-0 rounded-full" style={{ background: it.color }} aria-hidden />}
          <span className="truncate">{it.name}</span>
        </li>
      ))}
    </ul>
  )
}

function TipBox({ title, note, children }: { title: string; note?: string; children: ReactNode }) {
  return (
    <div className="max-w-80 rounded-md border bg-popover px-3 py-2 text-popover-foreground shadow-md">
      <p className="text-xs font-medium">{title}</p>
      {note && <p className="truncate font-mono text-[11px] text-muted-foreground">{note}</p>}
      <div className="mt-1.5 flex flex-col gap-1">{children}</div>
    </div>
  )
}

function TipRow({ color, value, unit, name, note }: { color: string; value: string; unit: string; name: string; note?: string }) {
  return (
    <div className="flex items-start gap-2">
      <span className="mt-[7px] h-0.5 w-3 shrink-0 rounded-full" style={{ background: color }} aria-hidden />
      <div className="min-w-0">
        <p className="text-sm font-semibold tabular-nums">{value} <span className="text-xs font-normal text-muted-foreground">{value === "—" ? "not reported" : unit}</span></p>
        <p className="truncate text-xs text-muted-foreground">{name}</p>
        {note && <p className="truncate font-mono text-[11px] text-muted-foreground">{note}</p>}
      </div>
    </div>
  )
}

function Segmented({ label, value, options, onChange, mono }: { label: string; value: string; options: { id: string; label: string }[]; onChange: (v: string) => void; mono?: boolean }) {
  return (
    <div role="radiogroup" aria-label={label} className="inline-flex w-fit flex-wrap gap-1 rounded-lg bg-muted/50 p-1">
      {options.map((o) => (
        <button key={o.id} type="button" role="radio" aria-checked={value === o.id} onClick={() => onChange(o.id)}
          className={cn("h-6 rounded-md px-2.5 text-xs transition-colors", mono && "font-mono",
            value === o.id ? "bg-background text-foreground shadow-xs" : "text-muted-foreground hover:text-foreground")}>
          {o.label}
        </button>
      ))}
    </div>
  )
}
