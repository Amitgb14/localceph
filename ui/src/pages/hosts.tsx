import { Loader2, Plus, Server, Trash2 } from "lucide-react"
import { useState } from "react"

import { ConfirmDialog } from "@/components/common/confirm-dialog"
import { EmptyState } from "@/components/common/empty-state"
import { PageHeader, SectionHeader } from "@/components/common/page-header"
import { Field, Note, Panel } from "@/components/common/panel"
import { StatusBadge } from "@/components/common/status-badge"
import { WithCluster } from "@/components/cluster/gates"
import { useCluster } from "@/components/cluster/provider"
import { Button } from "@/components/ui/button"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog"
import { Input } from "@/components/ui/input"
import { Switch } from "@/components/ui/switch"
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table"
import { daemonSort, hostRoles } from "@/lib/ceph"
import type { ClusterStatus, Host } from "@/lib/types"

const TH = "font-mono text-[11px] font-normal tracking-[0.06em] text-muted-foreground uppercase"

export function HostsPage() {
  return <WithCluster>{(s) => <Hosts s={s} />}</WithCluster>
}

function Hosts({ s }: { s: ClusterStatus }) {
  const { run, running } = useCluster()
  const [adding, setAdding] = useState(false)
  const [removing, setRemoving] = useState<Host | null>(null)
  const multi = s.mode === "multi"
  const busy = !!running
  const osdHosts = s.hosts.filter((h) => h.osd > 0).length

  return (
    <div className="flex flex-col gap-6">
      <PageHeader title="Hosts"
        description={multi ? "Add a machine, or move a host's data to the others and remove it." : "This cluster runs on one machine."}
        actions={multi && <Button size="sm" disabled={busy} onClick={() => setAdding(true)}><Plus className="size-3.5" />Add host</Button>} />

      {!multi && (
        <Note tone="ok">To spread the cluster over several machines, set <span className="font-mono">hosts</span> and <span className="font-mono">per_host</span> in the config file (<span className="font-mono">localceph.sh init</span> writes an example), then purge and run up.</Note>
      )}

      {s.pending.added.length > 0 && (
        <Panel>
          <div className="flex flex-wrap items-center justify-between gap-3">
            <SectionHeader title="In the config, not in the cluster yet" description={`${s.pending.added.join(", ")}: up checks them and starts their daemons.`} />
            <Button size="sm" disabled={busy} onClick={() => run({ cmd: "up" })}>Add {s.pending.added.length === 1 ? s.pending.added[0] : "them"} now</Button>
          </div>
        </Panel>
      )}
      {s.pending.grown.length > 0 && <Note tone="warn">The config gives {s.pending.grown.join(", ")} more daemons than it runs. Run up to start them.</Note>}
      {s.pending.removed.length > 0 && <Note tone="warn">{s.pending.removed.join(", ")} is no longer in the config but is still in the cluster. Use Remove on its row: that moves its data off first.</Note>}

      {s.hosts.length === 0 ? <EmptyState icon={Server} title="No hosts" description="The cluster has no hosts yet. Run up." /> : (
        <Table>
            <TableHeader className="bg-muted/30">
              <TableRow className="hover:bg-transparent">
                <TableHead className={TH}>Host</TableHead>
                <TableHead className={TH}>Daemons</TableHead>
                <TableHead className={TH}>State</TableHead>
                {multi && <TableHead className={TH + " text-right"}>Actions</TableHead>}
              </TableRow>
            </TableHeader>
            <TableBody>
              {s.hosts.map((h) => {
                const up = h.daemons.filter((d) => d.state === "running").length
                return (
                  <TableRow key={h.name}>
                    <TableCell className="align-top">
                      <p className="font-medium">{h.name}</p>
                      <p className="font-mono text-xs text-muted-foreground">{h.addr}</p>
                    </TableCell>
                    <TableCell className="align-top">
                      <p className="text-sm">{hostRoles(h)}</p>
                      <p className="max-w-md truncate font-mono text-xs text-muted-foreground" title={h.daemons.map((d) => d.name).join(" ")}>
                        {[...h.daemons].sort(daemonSort).map((d) => d.name).join(" ") || "—"}
                      </p>
                    </TableCell>
                    <TableCell className="align-top">
                      {!h.reachable ? <span title={h.error}><StatusBadge outcome="down" size="sm" /></span>
                        : up === h.daemons.length ? <StatusBadge outcome="healthy" label={`${up} running`} size="sm" />
                          : <StatusBadge outcome="warn" label={`${up} of ${h.daemons.length} running`} size="sm" />}
                    </TableCell>
                    {multi && (
                      <TableCell className="text-right align-top">
                        <Button size="sm" variant="outline" disabled={busy || s.hosts.length < 2} onClick={() => setRemoving(h)}><Trash2 className="size-3.5" />Remove</Button>
                      </TableCell>
                    )}
                  </TableRow>
                )
              })}
            </TableBody>
        </Table>
      )}

      {multi && <AddHostDialog open={adding} onOpenChange={setAdding} s={s} />}
      {removing && (
        <ConfirmDialog open onOpenChange={(o) => !o && setRemoving(null)} destructive action={`Remove ${removing.name}`} typeToConfirm={removing.name}
          title={<>Remove <span className="font-mono">{removing.name}</span>?</>}
          description={<>Its OSDs are emptied first: the data moves to the other hosts, which can take a while. Then its daemons leave the cluster, and the host is wiped: containers, data{removing.osd > 0 ? ", and any disks in its osd_devices" : ""}. It also leaves <span className="font-mono">hosts</span> in the config.</>}
          onConfirm={() => run({ cmd: "remove-host", name: removing.name })}>
          {removing.osd > 0 && osdHosts - 1 < 3 && <Note tone="warn">Only {osdHosts - 1} {osdHosts - 1 === 1 ? "host" : "hosts"} with OSDs remain: with pool_size auto, pools drop to {Math.max(osdHosts - 1, 1)} copies.</Note>}
          {removing.mon > 0 && s.hosts.filter((h) => h.mon > 0).length - 1 === 0 && <Note tone="warn">This host runs the only monitor: localceph refuses. Add a MON elsewhere first.</Note>}
          {!removing.reachable && <Note tone="warn">{removing.name} isn't answering: it is removed from the cluster, but not wiped. The output says how to wipe it later.</Note>}
        </ConfirmDialog>
      )}
    </div>
  )
}

function AddHostDialog({ open, onOpenChange, s }: { open: boolean; onOpenChange: (o: boolean) => void; s: ClusterStatus }) {
  const { run } = useCluster()
  const like = s.hosts[0]
  const [name, setName] = useState("")
  const [addr, setAddr] = useState("")
  const [mon, setMon] = useState(!!like?.mon)
  const [mgr, setMgr] = useState(!!like?.mgr)
  const [osd, setOsd] = useState(String(like?.osd ?? 1))
  const [rgw, setRgw] = useState(String(like?.rgw ?? 0))
  const [devices, setDevices] = useState("")
  const [busy, setBusy] = useState<"check" | "add" | null>(null)

  const nameErr = name && !/^[a-z][a-z0-9-]{0,30}$/.test(name) ? "Lowercase letters, digits and -, starting with a letter."
    : s.hosts.some((h) => h.name === name) ? "A host has that name already." : ""
  const addrErr = addr && !/^[A-Za-z0-9.:-]{1,64}$/.test(addr) ? "An IP address or host name." : s.hosts.some((h) => h.addr === addr) ? "A host has that address already." : ""
  const valid = name && addr && !nameErr && !addrErr && /^\d+$/.test(osd) && /^\d+$/.test(rgw)
  const monsAfter = s.hosts.filter((h) => h.mon > 0).length + (mon ? 1 : 0)

  const go = async (check_only: boolean) => {
    setBusy(check_only ? "check" : "add")
    const job = await run({ cmd: "add-host", name, addr, mon: mon ? 1 : 0, mgr: mgr ? 1 : 0, osd: Number(osd), rgw: Number(rgw), devices: devices || undefined, check_only })
    setBusy(null)
    if (job && !check_only) { onOpenChange(false); setName(""); setAddr(""); setDevices("") }
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="sm:max-w-lg">
        <DialogHeader>
          <DialogTitle>Add a host</DialogTitle>
          <DialogDescription>It goes into <span className="font-mono">hosts</span> in the config file, then up runs the pre-flight check on it, copies the keys and starts its daemons. The controller must reach it by SSH with a key.</DialogDescription>
        </DialogHeader>
        <div className="grid gap-4 sm:grid-cols-2">
          <Field label="Name" htmlFor="h-name" hint={nameErr ? <span className="text-destructive">{nameErr}</span> : "As it appears in daemon names: mon.node4."}>
            <Input id="h-name" value={name} onChange={(e) => setName(e.target.value.trim())} placeholder="node4" aria-invalid={!!nameErr} />
          </Field>
          <Field label="Address" htmlFor="h-addr" hint={addrErr ? <span className="text-destructive">{addrErr}</span> : "The address the other hosts use."}>
            <Input id="h-addr" value={addr} onChange={(e) => setAddr(e.target.value.trim())} placeholder="192.168.1.14" className="font-mono" aria-invalid={!!addrErr} />
          </Field>
          <Field label="OSDs" htmlFor="h-osd"><Input id="h-osd" value={osd} onChange={(e) => setOsd(e.target.value)} inputMode="numeric" /></Field>
          <Field label="RGWs" htmlFor="h-rgw"><Input id="h-rgw" value={rgw} onChange={(e) => setRgw(e.target.value)} inputMode="numeric" /></Field>
          <div className="sm:col-span-2">
            <Field label="OSD devices" htmlFor="h-dev" hint="Optional. Comma-separated; leave empty to use the config's osd_devices (or image files).">
              <Input id="h-dev" value={devices} onChange={(e) => setDevices(e.target.value)} placeholder="/dev/nvme0n1, /dev/nvme1n1" className="font-mono" />
            </Field>
          </div>
          <label className="flex items-center justify-between gap-3 border-t pt-4 text-sm sm:col-span-2">
            <span>Monitor (MON)<span className="block text-xs text-muted-foreground">Joins the running quorum.</span></span>
            <Switch checked={mon} onCheckedChange={setMon} aria-label="Run a monitor" />
          </label>
          <label className="flex items-center justify-between gap-3 text-sm sm:col-span-2">
            <span>Manager (MGR)<span className="block text-xs text-muted-foreground">A standby, ready to take over.</span></span>
            <Switch checked={mgr} onCheckedChange={setMgr} aria-label="Run a manager" />
          </label>
        </div>
        {mon && monsAfter % 2 === 0 && <Note tone="warn">{monsAfter} monitors is an even number: it survives no more failures than {monsAfter - 1}.</Note>}
        <DialogFooter>
          <Button variant="outline" onClick={() => onOpenChange(false)}>Cancel</Button>
          <Button variant="outline" disabled={!valid || !!busy} onClick={() => go(true)}>{busy === "check" && <Loader2 className="size-3.5 animate-spin" />}Check only</Button>
          <Button disabled={!valid || !!busy} onClick={() => go(false)}>{busy === "add" && <Loader2 className="size-3.5 animate-spin" />}Add host</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  )
}
