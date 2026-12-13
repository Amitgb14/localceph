import { ChevronDown, Loader2, Play, Plus, Save, ShieldCheck, Trash2 } from "lucide-react"
import { useCallback, useEffect, useMemo, useState, type ReactNode } from "react"
import { toast } from "sonner"

import { EmptyState } from "@/components/common/empty-state"
import { PageHeader, SectionHeader } from "@/components/common/page-header"
import { Field, Note, Panel } from "@/components/common/panel"
import { PageSkeleton } from "@/components/cluster/gates"
import { AccessDialog, AccessLine, DiskPicker, useProbes } from "@/components/cluster/host-access"
import { useCluster } from "@/components/cluster/provider"
import { Button } from "@/components/ui/button"
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from "@/components/ui/collapsible"
import { Input } from "@/components/ui/input"
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select"
import { api } from "@/lib/api"
import { cn } from "@/lib/utils"
import { Plug } from "lucide-react"

/** GET /api/config (`localceph.sh config show --json`). */
interface ConfigShow {
  file: string; default_path: string
  values: Record<string, string>; effective: Record<string, string>
  profile: string; multi: boolean; env: string[]; cluster: boolean
}

interface HostRow { name: string; addr: string; osd: string; devices: string; locked: boolean }
type Counts = { mon: string; mgr: string; osd: string; rgw: string }

const PROFILES = [
  { id: "dev", title: "Development", about: "Anything goes: OSDs on image files, relaxed warnings. Fast to start on any machine." },
  { id: "benchmark", title: "Benchmark", about: "Real disks only, no debug logging, steady CPU clocks, so results compare." },
  { id: "production", title: "Production-like", about: "Ceph's own defaults: 3 copies, 3+ hosts, 3+ MONs. For realistic testing." },
]
const RELEASES = [
  { id: "umbrella", label: "Umbrella (v21)" },
  { id: "tentacle", label: "Tentacle (v20)" },
  { id: "squid", label: "Squid (v19)" },
]

const NAME_RE = /^[a-z][a-z0-9-]{0,30}$/
const ADDR_RE = /^[A-Za-z0-9.:-]{1,64}$/
const SIZE_RE = /^\d+(\.\d+)?[KMGTkmgt]?$/
const isNum = (v: string) => /^\d+$/.test(v)

function parseHosts(hosts: string, values: Record<string, string>, locked: boolean): HostRow[] {
  return hosts.split(",").map((x) => x.trim()).filter(Boolean).map((item, i) => {
    const [name, addr] = item.includes("=") ? item.split("=", 2) : [`node${i + 1}`, item]
    return { name, addr, osd: values[`${name}.osd`] ?? "", devices: values[`${name}.osd_devices`] ?? "", locked }
  })
}
function parsePerHost(s: string): Counts {
  const o: Counts = { mon: "1", mgr: "1", osd: "1", rgw: "0" }
  for (const kv of s.split(/\s+/)) { const [k, v] = kv.split("="); if (k in o && v) o[k as keyof Counts] = v }
  return o
}

export function SetupPage() {
  const [cfg, setCfg] = useState<ConfigShow | null>(null)
  const [err, setErr] = useState<string | null>(null)
  const load = useCallback(async () => {
    try { setCfg(await api<ConfigShow>("/api/config")); setErr(null) } catch (e) { setErr((e as Error).message) }
  }, [])
  useEffect(() => { void load() }, [load])
  if (err) return <EmptyState icon={Plug} title="Can't read the settings" description={err} />
  if (!cfg) return <PageSkeleton />
  return <SetupForm cfg={cfg} key={JSON.stringify(cfg.values) + cfg.cluster} onSaved={setCfg} />
}

function SetupForm({ cfg, onSaved }: { cfg: ConfigShow; onSaved: (c: ConfigShow) => void }) {
  const { run, running, refresh } = useCluster()
  const e = cfg.effective
  const exists = cfg.cluster
  const [version, setVersion] = useState(e.version || "umbrella")
  const [profile, setProfile] = useState(cfg.profile || "dev")
  const [multi, setMulti] = useState(cfg.multi)
  const [single, setSingle] = useState<Counts>({ mon: e.mon, mgr: e.mgr, osd: e.osd, rgw: e.rgw })
  const [perHost, setPerHost] = useState<Counts>(parsePerHost(e.per_host))
  const [rows, setRows] = useState<HostRow[]>(() => {
    const r = parseHosts(e.hosts, cfg.values, exists && cfg.multi)
    return r.length ? r : [{ name: "node1", addr: "", osd: "", devices: "", locked: false }]
  })
  const [disks, setDisks] = useState(!!e.osd_devices)
  const [devices, setDevices] = useState(e.osd_devices)
  const [osdSize, setOsdSize] = useState(e.osd_size)
  const [sshUser, setSshUser] = useState(e.ssh_user)
  const [sshSudo, setSshSudo] = useState(e.ssh_sudo || "auto")
  const [adv, setAdv] = useState<Record<string, string>>({
    pool_size: e.pool_size, public_network: cfg.values.public_network ?? "", cluster_network: e.cluster_network,
    rgw_port: e.rgw_port, rgw_bind: e.rgw_bind ?? "", data_dir: e.data_dir, results_dir: e.results_dir,
  })
  const [busy, setBusy] = useState<string | null>(null)
  const probes = useProbes()
  const [access, setAccess] = useState<{ addr: string; user: string; sudoOnly: boolean } | null>(null)
  const splitDevs = (v: string) => v.split(",").map((x) => x.trim()).filter(Boolean)
  const setRow = (i: number, patch: Partial<HostRow>) => setRows((rs) => rs.map((y, j) => (j === i ? { ...y, ...patch } : y)))

  // Check every host we haven't checked as this user; this machine too when picking its disks.
  const { probe, get } = probes
  const addrKey = rows.map((r) => r.addr).join(",")
  useEffect(() => {
    if (multi) for (const r of rows) { if (ADDR_RE.test(r.addr) && !get(r.addr, sshUser)) void probe(r.addr, sshUser) }
    else if (disks && !get("127.0.0.1", "")) void probe("127.0.0.1", "")
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [multi, disks, sshUser, addrKey])

  // What would be written, key by key ("" = back to the default).
  const draft = useMemo(() => {
    const d: Record<string, string> = { version, profile, osd_devices: disks ? devices.replace(/\s*,\s*/g, ", ").trim() : "" }
    if (!disks) d.osd_size = osdSize
    if (multi) {
      d.hosts = rows.map((r) => `${r.name}=${r.addr}`).join(", ")
      d.per_host = `mon=${perHost.mon} mgr=${perHost.mgr} osd=${perHost.osd} rgw=${perHost.rgw}`
      d.ssh_user = sshUser
      d.ssh_sudo = sshSudo
      for (const r of rows) { d[`${r.name}.osd`] = r.osd; d[`${r.name}.osd_devices`] = disks ? r.devices : "" }
    } else {
      d.hosts = ""
      Object.assign(d, single)
    }
    Object.assign(d, adv)
    return d
  }, [version, profile, disks, devices, osdSize, multi, rows, perHost, sshUser, sshSudo, single, adv])

  const changes = useMemo(() => {
    const set: Record<string, string> = {}, unset: string[] = []
    for (const [k, v] of Object.entries(draft)) {
      const now = k.includes(".") ? (cfg.values[k] ?? "") : k === "public_network" ? (cfg.values[k] ?? "") : (e[k] ?? "")
      if (v === now) continue
      if (v === "") { if (k in cfg.values) unset.push(k) } else set[k] = v
    }
    // Hosts that left the list take their own settings with them.
    for (const k of Object.keys(cfg.values)) {
      if (k.includes(".") && !(k in draft) && multi && !rows.some((r) => k.startsWith(r.name + "."))) unset.push(k)
    }
    return { set, unset, n: Object.keys(set).length + unset.length }
  }, [draft, cfg, e, multi, rows])

  // Problems that stop saving, by field.
  const problems: string[] = []
  const counts = multi ? perHost : single
  for (const k of ["mon", "mgr", "osd", "rgw"] as const) if (!isNum(counts[k])) problems.push(`${k.toUpperCase()} must be a number.`)
  if (!multi && isNum(single.mon) && (+single.mon < 1 || +single.mon > 9)) problems.push("MON must be 1 to 9.")
  if (multi && (+perHost.mon > 1 || +perHost.mgr > 1)) problems.push("At most 1 MON and 1 MGR per host.")
  if (!disks && !SIZE_RE.test(osdSize)) problems.push("OSD image size: e.g. 10G.")
  if (disks && !devices.trim() && (!multi || rows.some((r) => !r.devices))) {
    problems.push(multi ? "Pick disks for every host, or give default disks." : "List at least one disk, or use image files.")
  }
  if (multi) {
    const names = new Set<string>(), addrs = new Set<string>()
    rows.forEach((r, i) => {
      if (!NAME_RE.test(r.name)) problems.push(`Host ${i + 1}: name must be lowercase letters, digits and -.`)
      if (!ADDR_RE.test(r.addr)) problems.push(`Host ${r.name || i + 1}: needs an address.`)
      if (r.osd && !isNum(r.osd)) problems.push(`Host ${r.name}: OSDs must be a number.`)
      if (names.has(r.name)) problems.push(`Host name ${r.name} appears twice.`)
      if (r.addr && addrs.has(r.addr)) problems.push(`Address ${r.addr} appears twice.`)
      names.add(r.name); addrs.add(r.addr)
    })
  }

  const save = async () => {
    if (!changes.n) return true
    try {
      const next = await api<ConfigShow>("/api/config", { set: changes.set, unset: changes.unset })
      toast.success("Settings saved")
      onSaved(next)
      void refresh()
      return true
    } catch (x) {
      toast.error((x as Error).message)
      return false
    }
  }
  const saveThen = async (what: "save" | "check" | "up") => {
    setBusy(what)
    try {
      if (!(await save())) return
      if (what !== "save") await run({ cmd: what })
    } finally { setBusy(null) }
  }

  const lockedHint = "Fixed once the cluster exists. Purge it to change this."
  const totalOsd = multi ? rows.reduce((a, r) => a + Number(r.osd || perHost.osd || 0), 0) : Number(single.osd || 0)
  const blocked = problems.length > 0 || !!running || !!busy

  return (
    <div className="flex flex-col gap-6 pb-24">
      <PageHeader title="Setup"
        description={<>The settings localceph builds the cluster from, saved in <span className="font-mono text-xs break-all">{cfg.file || cfg.default_path}</span>{cfg.file ? "" : " (created on first save)"}.</>} />

      {exists && <Note tone="ok">The cluster exists. Saving more daemons or more hosts and choosing Apply adds them. Release, profile, storage and networks are fixed until you purge it.</Note>}
      {cfg.env.length > 0 && <Note tone="warn">These environment variables of the server override the file: {cfg.env.join(", ")}.</Note>}

      <Panel>
        <div className="flex flex-col gap-4">
          <SectionHeader title="Release and profile" description="The profile sets how strict the pre-flight check is." />
          <div className="max-w-xs">
            <Field label="Ceph release" htmlFor="s-ver" hint={exists ? lockedHint : undefined}>
              <Select value={version} onValueChange={setVersion} disabled={exists}>
                <SelectTrigger id="s-ver" className="w-full"><SelectValue /></SelectTrigger>
                <SelectContent>{RELEASES.map((r) => <SelectItem key={r.id} value={r.id}>{r.label}</SelectItem>)}</SelectContent>
              </Select>
            </Field>
          </div>
          <div role="radiogroup" aria-label="Profile" className="grid gap-3 sm:grid-cols-3">
            {PROFILES.map((p) => (
              <button key={p.id} type="button" role="radio" aria-checked={profile === p.id} disabled={exists} onClick={() => setProfile(p.id)}
                className={cn("flex flex-col gap-1 rounded-lg border p-3 text-left transition-colors disabled:cursor-not-allowed disabled:opacity-60",
                  profile === p.id ? "border-foreground/50 bg-muted/40" : "hover:bg-muted/20")}>
                <span className="text-sm font-medium">{p.title} <span className="font-mono text-xs text-muted-foreground">{p.id}</span></span>
                <span className="text-xs text-muted-foreground">{p.about}</span>
              </button>
            ))}
          </div>
        </div>
      </Panel>

      <Panel>
        <div className="flex flex-col gap-4">
          <SectionHeader title="Where it runs" description="One machine, or several reached over SSH from this one." />
          <Segmented label="Where it runs" value={multi ? "multi" : "single"} disabled={exists}
            options={[{ id: "single", label: "This machine" }, { id: "multi", label: "Several machines" }]}
            onChange={(v) => setMulti(v === "multi")} />

          {!multi ? (
            <div className="grid gap-4 sm:grid-cols-4">
              <CountField label="Monitors (MON)" value={single.mon} min={exists ? e.mon : undefined} onChange={(v) => setSingle({ ...single, mon: v })} hint="1, 3 or 5." />
              <CountField label="Managers (MGR)" value={single.mgr} min={exists ? e.mgr : undefined} onChange={(v) => setSingle({ ...single, mgr: v })} hint="1 is enough; 2 for failover." />
              <CountField label="OSDs" value={single.osd} min={exists ? e.osd : undefined} onChange={(v) => setSingle({ ...single, osd: v })} hint="Data daemons, one per disk or image." />
              <CountField label="S3 gateways (RGW)" value={single.rgw} min={exists ? e.rgw : undefined} onChange={(v) => setSingle({ ...single, rgw: v })} hint={`Ports from ${adv.rgw_port || "8080"}.`} />
            </div>
          ) : (
            <div className="flex flex-col gap-5">
              <div>
                <p className="mb-2 text-xs text-muted-foreground">On every host, unless a host says otherwise</p>
                <div className="grid gap-4 sm:grid-cols-4">
                  <CountField label="MON per host" value={perHost.mon} onChange={(v) => setPerHost({ ...perHost, mon: v })} hint="0 or 1." />
                  <CountField label="MGR per host" value={perHost.mgr} onChange={(v) => setPerHost({ ...perHost, mgr: v })} hint="0 or 1." />
                  <CountField label="OSDs per host" value={perHost.osd} onChange={(v) => setPerHost({ ...perHost, osd: v })} hint="A host can differ below." />
                  <CountField label="RGWs per host" value={perHost.rgw} onChange={(v) => setPerHost({ ...perHost, rgw: v })} hint="S3 gateways; 0 for none." />
                </div>
              </div>

              <div className="flex flex-col gap-2">
                <div className="hidden grid-cols-[minmax(0,1fr)_minmax(0,1.6fr)_8.5rem] gap-2 px-1 text-xs text-muted-foreground sm:grid">
                  <span>Name</span><span>Address</span><span>OSDs</span>
                </div>
                {rows.map((r, i) => (
                  <div key={i} className="grid grid-cols-2 gap-2 border-b pb-2 last-of-type:border-0 sm:grid-cols-[minmax(0,1fr)_minmax(0,1.6fr)_8.5rem] sm:border-0 sm:pb-0">
                    <Input aria-label={`Host ${i + 1} name`} value={r.name} disabled={r.locked} placeholder={`node${i + 1}`}
                      onChange={(x) => setRows(rows.map((y, j) => (j === i ? { ...y, name: x.target.value.trim() } : y)))} />
                    <Input aria-label={`Host ${i + 1} address`} value={r.addr} disabled={r.locked} placeholder="192.168.1.11" className="font-mono"
                      onChange={(x) => setRow(i, { addr: x.target.value.trim() })} />
                    <div className="col-span-2 flex items-center gap-2 sm:col-span-1">
                    <span className="text-xs text-muted-foreground sm:hidden">OSDs</span>
                    <Input aria-label={`Host ${i + 1} OSDs`} value={r.osd} placeholder={perHost.osd} inputMode="numeric"
                      onChange={(x) => setRows(rows.map((y, j) => (j === i ? { ...y, osd: x.target.value.trim() } : y)))} />
                    <Button size="icon" variant="ghost" aria-label={`Remove host ${r.name || i + 1} from the list`} disabled={r.locked || rows.length === 1}
                      onClick={() => setRows(rows.filter((_, j) => j !== i))}><Trash2 className="size-3.5" /></Button>
                    </div>
                    {ADDR_RE.test(r.addr) && (
                      <div className="col-span-full flex flex-col gap-2 pb-2 pl-1">
                        <AccessLine addr={r.addr} entry={get(r.addr, sshUser)} needSudo={sshSudo !== "false"} onRetry={() => void probe(r.addr, sshUser)}
                          onSetup={(sudoOnly) => setAccess({ addr: r.addr, user: get(r.addr, sshUser)?.probe?.user ?? sshUser, sudoOnly })} />
                        {disks && (
                          <DiskPicker probe={get(r.addr, sshUser)?.probe} selected={splitDevs(r.devices)} disabled={exists}
                            onChange={(paths) => setRow(i, { devices: paths.join(", "), osd: paths.length ? String(paths.length) : "" })} />
                        )}
                      </div>
                    )}
                  </div>
                ))}
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <Button size="sm" variant="outline" className="border-dashed"
                    onClick={() => setRows([...rows, { name: `node${rows.length + 1}`, addr: "", osd: "", devices: "", locked: false }])}>
                    <Plus className="size-3.5" />Add a host
                  </Button>
                  <span className="text-xs text-muted-foreground">{rows.length} hosts · {totalOsd} OSDs · {rows.length * Number(perHost.mon || 0)} MONs</span>
                </div>
                {exists && <p className="text-xs text-muted-foreground">Hosts already in the cluster are removed on the Hosts page, which moves their data off first.</p>}
              </div>

              <div className="grid gap-4 border-t pt-4 sm:grid-cols-2">
                <Field label="SSH user" htmlFor="s-user" hint="Optional. Who the controller logs in as; empty means your own user name.">
                  <Input id="s-user" value={sshUser} onChange={(x) => setSshUser(x.target.value.trim())} placeholder="root" />
                </Field>
                <Field label="sudo on the hosts" htmlFor="s-sudo" hint="auto: sudo unless the user is root. It must not ask for a password.">
                  <Select value={sshSudo} onValueChange={setSshSudo}>
                    <SelectTrigger id="s-sudo" className="w-full"><SelectValue /></SelectTrigger>
                    <SelectContent>{["auto", "true", "false"].map((v) => <SelectItem key={v} value={v}>{v}</SelectItem>)}</SelectContent>
                  </Select>
                </Field>
              </div>
              <Note tone="warn">The controller logs in to every host with an SSH key, without a password prompt (ssh-copy-id). Run Check first: it tests the login, sudo, disks and ports on each host.</Note>
            </div>
          )}
          {multi && +perHost.mon * rows.length > 0 && (+perHost.mon * rows.length) % 2 === 0 && <Note tone="warn">{+perHost.mon * rows.length} monitors in all: an even number survives no more failures than one fewer.</Note>}
          {!multi && isNum(single.mon) && +single.mon % 2 === 0 && <Note tone="warn">{single.mon} monitors: an even number survives no more failures than {+single.mon - 1}.</Note>}
        </div>
      </Panel>

      <Panel>
        <div className="flex flex-col gap-4">
          <SectionHeader title="OSD storage" description="Where each OSD keeps its data." />
          <Segmented label="OSD storage" value={disks ? "disks" : "files"} disabled={exists}
            options={[{ id: "files", label: "Image files" }, { id: "disks", label: "Disks" }]} onChange={(v) => setDisks(v === "disks")} />
          {!disks ? (
            <div className="max-w-xs">
              <Field label="Size of each image" htmlFor="s-size" hint={exists ? lockedHint : "Files grow as data arrives. Good for dev; not for benchmarks."}>
                <Input id="s-size" value={osdSize} disabled={exists} onChange={(x) => setOsdSize(x.target.value.trim())} placeholder="10G" className="font-mono" />
              </Field>
            </div>
          ) : (
            <Field label={multi ? "Default disks, for hosts with none picked above" : "Disks, one per OSD, in order"} htmlFor="s-dev"
              hint={exists ? lockedHint : <>Comma-separated, e.g. /dev/nvme0n1, /dev/nvme1n1. Needs root (run the UI with sudo). Disks that hold data are refused; erasing them needs FORCE=1 on the command line.{multi ? " Same names on every host." : ""}</>}>
              <Input id="s-dev" value={devices} disabled={exists} onChange={(x) => setDevices(x.target.value)} placeholder="/dev/nvme0n1, /dev/nvme1n1" className="font-mono" />
            </Field>
          )}
          {disks && !multi && (
            <DiskPicker probe={get("127.0.0.1", "")?.probe} selected={splitDevs(devices)} disabled={exists}
              onChange={(paths) => { setDevices(paths.join(", ")); if (paths.length) setSingle({ ...single, osd: String(paths.length) }) }} />
          )}
        </div>
      </Panel>

      <Collapsible>
        <Panel>
          <CollapsibleTrigger className="group flex w-full items-center justify-between text-left">
            <SectionHeader title="Network and other settings" description="Most clusters need none of these." />
            <ChevronDown className="size-4 text-muted-foreground transition-transform group-data-[state=open]:rotate-180" />
          </CollapsibleTrigger>
          <CollapsibleContent>
            <div className="mt-4 grid gap-4 sm:grid-cols-2">
              <AdvField k="pool_size" label="Copies of the data (pool_size)" hint="auto: up to 3, one per host (or OSD on one machine)." adv={adv} setAdv={setAdv} />
              <AdvField k="rgw_port" label="First S3 port" hint="Each further RGW uses the next port." adv={adv} setAdv={setAdv} />
              <Field label="S3 reachable from"
                hint={adv.rgw_bind === "0.0.0.0"
                  ? "Other machines can use S3 (open the port in the firewall if needed). Ceph itself stays local. Applied at the next start; S3 pauses a few seconds."
                  : "Only where Ceph itself listens. Applied at the next start."}>
                <Segmented label="S3 reachable from" value={adv.rgw_bind === "0.0.0.0" ? "net" : "local"}
                  options={[{ id: "local", label: multi ? "Each host's address" : "This machine" }, { id: "net", label: "The network (0.0.0.0)" }]}
                  onChange={(v) => setAdv({ ...adv, rgw_bind: v === "net" ? "0.0.0.0" : "" })} />
              </Field>
              <AdvField k="public_network" label="Public network" hint="Optional, e.g. 192.168.1.0/24. Empty: the hosts' own addresses." adv={adv} setAdv={setAdv} locked={exists} mono />
              <AdvField k="cluster_network" label="Replication network" hint="Optional. A separate network for copying data between OSDs." adv={adv} setAdv={setAdv} locked={exists} mono />
              <AdvField k="data_dir" label="Data folder" hint="Where daemons keep their data on each host." adv={adv} setAdv={setAdv} locked={exists} mono />
              <AdvField k="results_dir" label="Benchmark results folder" adv={adv} setAdv={setAdv} mono />
            </div>
          </CollapsibleContent>
        </Panel>
      </Collapsible>

      <AccessDialog target={access} onClose={() => setAccess(null)}
        onDone={(user) => {
          const was = access
          if (!was) return
          toast.success(`${user}@${was.addr} is set up`)
          if (multi && user !== was.user) setSshUser(user)
          else void probe(was.addr, sshUser)
        }} />

      {problems.length > 0 && <Note tone="warn">{problems[0]}{problems.length > 1 ? ` (and ${problems.length - 1} more)` : ""}</Note>}

      <div className="sticky bottom-0 z-10 -mx-4 flex flex-wrap items-center justify-end gap-2 border-t bg-background/90 px-4 py-3 backdrop-blur md:-mx-10 md:px-10">
        <span className="mr-auto text-xs text-muted-foreground">{changes.n ? `${changes.n} unsaved ${changes.n === 1 ? "change" : "changes"}` : "No unsaved changes"}</span>
        <Button variant="outline" disabled={blocked || !changes.n} onClick={() => saveThen("save")}>
          {busy === "save" ? <Loader2 className="size-3.5 animate-spin" /> : <Save className="size-3.5" />}Save
        </Button>
        <Button variant="outline" disabled={blocked} onClick={() => saveThen("check")}>
          {busy === "check" ? <Loader2 className="size-3.5 animate-spin" /> : <ShieldCheck className="size-3.5" />}{changes.n ? "Save and check" : "Check"}
        </Button>
        <Button disabled={blocked} onClick={() => saveThen("up")}>
          {busy === "up" ? <Loader2 className="size-3.5 animate-spin" /> : <Play className="size-3.5" />}
          {exists ? (changes.n ? "Save and apply" : "Apply") : (changes.n ? "Save and create cluster" : "Create cluster")}
        </Button>
      </div>
    </div>
  )
}

function CountField({ label, value, onChange, hint, min }: { label: string; value: string; onChange: (v: string) => void; hint?: ReactNode; min?: string }) {
  const id = `c-${label.replace(/\W+/g, "-")}`
  const low = min !== undefined && /^\d+$/.test(value) && +value < +min
  return (
    <Field label={label} htmlFor={id} hint={low ? <span className="text-caution">The cluster has {min}: lower counts are not removed.</span> : hint}>
      <Input id={id} value={value} inputMode="numeric" onChange={(x) => onChange(x.target.value.trim())} aria-invalid={!/^\d+$/.test(value)} />
    </Field>
  )
}

function AdvField({ k, label, hint, adv, setAdv, locked, mono }: {
  k: string; label: string; hint?: string; adv: Record<string, string>; setAdv: (a: Record<string, string>) => void; locked?: boolean; mono?: boolean
}) {
  return (
    <Field label={label} htmlFor={`a-${k}`} hint={locked ? "Fixed once the cluster exists." : hint}>
      <Input id={`a-${k}`} value={adv[k]} disabled={locked} onChange={(x) => setAdv({ ...adv, [k]: x.target.value.trim() })} className={mono ? "font-mono text-xs" : undefined} />
    </Field>
  )
}

function Segmented({ label, value, options, onChange, disabled }: {
  label: string; value: string; options: { id: string; label: string }[]; onChange: (v: string) => void; disabled?: boolean
}) {
  return (
    <div role="radiogroup" aria-label={label} className="inline-flex w-fit flex-wrap gap-1 rounded-lg bg-muted/50 p-1">
      {options.map((o) => (
        <button key={o.id} type="button" role="radio" aria-checked={value === o.id} disabled={disabled} onClick={() => onChange(o.id)}
          className={cn("h-7 rounded-md px-3 text-xs transition-colors disabled:cursor-not-allowed",
            value === o.id ? "bg-background text-foreground shadow-xs" : "text-muted-foreground hover:text-foreground disabled:hover:text-muted-foreground")}>
          {o.label}
        </button>
      ))}
    </div>
  )
}
