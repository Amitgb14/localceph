import { KeyRound, Loader2, RefreshCw } from "lucide-react"
import { useCallback, useRef, useState } from "react"
import { toast } from "sonner"

import { Field } from "@/components/common/panel"
import { StatusBadge } from "@/components/common/status-badge"
import { useCluster } from "@/components/cluster/provider"
import { Button } from "@/components/ui/button"
import { Checkbox } from "@/components/ui/checkbox"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog"
import { Input } from "@/components/ui/input"
import { api } from "@/lib/api"
import { bytesText } from "@/lib/ceph"
import type { Job } from "@/lib/types"
import { cn } from "@/lib/utils"

/** GET /api/probe (`localceph.sh probe ADDR --json`). */
export interface Probe {
  addr: string; user: string; local: boolean
  login: "ok" | "hostkey" | "hostkey-changed" | "denied" | "unreachable" | "error"
  message: string
  sudo: "root" | "ok" | "password" | "missing" | ""
  cpus: number | null; memory: number | null; runtime: string
  disks: { path: string; size: number; rotational: boolean; state: string; model: string }[]
}
type Entry = { loading: boolean; probe?: Probe; error?: string }

const probeKey = (addr: string, user: string) => `${user}@${addr}`

/** Probes by user@addr, kept for the page's lifetime. */
export function useProbes() {
  const [map, setMap] = useState<Record<string, Entry>>({})
  const inflight = useRef(new Set<string>())
  const probe = useCallback(async (addr: string, user: string) => {
    const k = probeKey(addr, user)
    if (!addr || inflight.current.has(k)) return
    inflight.current.add(k)
    setMap((m) => ({ ...m, [k]: { ...m[k], loading: true } }))
    try {
      const p = await api<Probe>(`/api/probe?addr=${encodeURIComponent(addr)}${user ? `&user=${encodeURIComponent(user)}` : ""}`)
      setMap((m) => ({ ...m, [k]: { loading: false, probe: p } }))
    } catch (e) {
      setMap((m) => ({ ...m, [k]: { loading: false, error: (e as Error).message } }))
    } finally {
      inflight.current.delete(k)
    }
  }, [])
  const get = (addr: string, user: string): Entry | undefined => map[probeKey(addr, user)]
  return { probe, get }
}

/** One line under a host: can we log in, sudo, how big is it. */
export function AccessLine({ addr, entry, needSudo, onRetry, onSetup }: {
  addr: string; entry?: Entry; needSudo: boolean; onRetry: () => void; onSetup: (sudoOnly: boolean) => void
}) {
  if (!addr) return null
  if (!entry || (entry.loading && !entry.probe)) {
    return <p className="flex items-center gap-1.5 text-xs text-muted-foreground"><Loader2 className="size-3 animate-spin" />Checking access to {addr}…</p>
  }
  if (entry.error) {
    return <Line badge={<StatusBadge size="sm" outcome="unknown" label="Not checked" />} text={entry.error} onRetry={onRetry} busy={entry.loading} />
  }
  const p = entry.probe!
  const facts = [p.cpus && `${p.cpus} CPUs`, p.memory && `${bytesText(p.memory)} memory`, p.runtime ? p.runtime.replace(/ version/, "") : "no podman or docker"]
    .filter(Boolean).join(" · ")
  if (p.login === "ok") {
    const sudoOk = !needSudo || p.sudo === "ok" || p.sudo === "root"
    return (
      <Line badge={<StatusBadge size="sm" outcome={sudoOk ? "healthy" : "warn"} label={sudoOk ? (p.local ? "This machine" : "Ready") : "sudo needs a password"} />}
        text={sudoOk ? <>{p.local ? "" : `${p.user} · `}{facts}</>
          : p.local ? <>On this machine, run once: <span className="font-mono">echo "{p.user} ALL=(ALL) NOPASSWD: ALL" | sudo tee /etc/sudoers.d/localceph-{p.user}</span>, or set sudo to false.</>
          : <>{p.user} · {facts}</>}
        onRetry={onRetry} busy={entry.loading}
        action={!sudoOk && !p.local && <Button size="xs" variant="outline" onClick={() => onSetup(true)}><KeyRound className="size-3" />Set up sudo</Button>} />
    )
  }
  const words: Record<string, string> = {
    hostkey: "Not set up yet", "hostkey-changed": "Host key changed", denied: "No key login", unreachable: "Unreachable", error: "Can't log in",
  }
  const fixable = p.login === "hostkey" || p.login === "denied"
  return (
    <Line badge={<StatusBadge size="sm" outcome={fixable ? "warn" : "unhealthy"} label={words[p.login] ?? p.login} />}
      text={`${p.user}@${p.addr}: ${p.message}`} onRetry={onRetry} busy={entry.loading}
      action={fixable && <Button size="xs" onClick={() => onSetup(false)}><KeyRound className="size-3" />Set up access</Button>} />
  )
}

function Line({ badge, text, action, onRetry, busy }: { badge: React.ReactNode; text: React.ReactNode; action?: React.ReactNode; onRetry: () => void; busy: boolean }) {
  return (
    <div className="flex flex-wrap items-center gap-x-2 gap-y-1">
      {badge}
      <span className="flex-1 sm:hidden" />
      <span className="order-last w-full min-w-0 text-xs break-words text-muted-foreground sm:order-none sm:w-auto sm:flex-1">{text}</span>
      {action}
      <Button size="icon" variant="ghost" className="size-6" aria-label="Check again" onClick={onRetry} disabled={busy}>
        <RefreshCw className={cn("size-3", busy && "animate-spin")} />
      </Button>
    </div>
  )
}

/** Free disks of a host as toggles; disks in use are shown but can't be picked. */
export function DiskPicker({ probe, selected, onChange, disabled }: {
  probe?: Probe; selected: string[]; onChange: (paths: string[]) => void; disabled?: boolean
}) {
  if (!probe || probe.login !== "ok") return null
  if (!probe.disks.length) return <p className="text-xs text-muted-foreground">No disks found on {probe.addr}.</p>
  return (
    <div className="flex flex-wrap gap-1.5" role="group" aria-label={`Disks on ${probe.addr}`}>
      {probe.disks.map((d) => {
        const free = d.state === "free"
        const on = selected.includes(d.path)
        return (
          <button key={d.path} type="button" aria-pressed={on} disabled={disabled || (!free && !on)}
            title={free ? d.model : `${d.state}: in use, so it can't hold an OSD`}
            onClick={() => onChange(on ? selected.filter((x) => x !== d.path) : [...selected, d.path])}
            className={cn("flex items-center gap-1.5 rounded-md border px-2 py-1 text-left text-xs transition-colors disabled:cursor-not-allowed",
              on ? "border-foreground/50 bg-muted/60 text-foreground" : "text-muted-foreground hover:bg-muted/30",
              !free && !on && "opacity-50")}>
            <span className="font-mono">{d.path.replace("/dev/", "")}</span>
            <span className="tabular-nums">{bytesText(d.size)}</span>
            <span>{d.rotational ? "HDD" : "SSD"}</span>
            {!free && <span className="text-caution">{d.state}</span>}
          </button>
        )
      })}
    </div>
  )
}

/** Install this machine's SSH key on a host with its password (used once, never stored). */
export function AccessDialog({ target, onClose, onDone }: {
  target: { addr: string; user: string; sudoOnly: boolean } | null
  onClose: () => void
  onDone: (user: string) => void
}) {
  const { run } = useCluster()
  const [user, setUser] = useState("")
  const [pw, setPw] = useState("")
  const [sudo, setSudo] = useState(true)
  const [busy, setBusy] = useState(false)
  const open = !!target
  const effectiveUser = user || target?.user || ""

  const submit = async () => {
    if (!target || !pw) return
    setBusy(true)
    try {
      const job = await run({ cmd: "ssh-setup", addr: target.addr, user: effectiveUser, password: pw, sudo: effectiveUser !== "root" && sudo })
      setPw("")
      if (!job) return
      onClose()
      // Re-check the host once the job ends.
      for (let i = 0; i < 90; i++) {
        await new Promise((r) => setTimeout(r, 1500))
        const j = await api<Job>(`/api/jobs/${job.id}`).catch(() => null)
        if (j && j.state !== "running" && j.state !== "cancelling") {
          if (j.state === "ok") onDone(effectiveUser)
          else toast.error(`Access to ${target.addr} not set up: see the job's output`)
          return
        }
      }
    } finally {
      setBusy(false)
    }
  }

  return (
    <Dialog open={open} onOpenChange={(o) => { if (!o) { onClose(); setPw(""); setUser("") } }}>
      <DialogContent className="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>{target?.sudoOnly ? "Set up sudo on" : "Set up access to"} {target?.addr}</DialogTitle>
          <DialogDescription>
            This machine's SSH key is installed on the host (a key is created if there is none), so localceph can log in without a password from now on.
            The password is used once for that and is not saved.
          </DialogDescription>
        </DialogHeader>
        <form className="flex flex-col gap-4" onSubmit={(e) => { e.preventDefault(); void submit() }}>
          <Field label="User on the host" htmlFor="acc-user" hint="localceph logs in as the same user on every host.">
            <Input id="acc-user" value={effectiveUser} autoComplete="off" onChange={(e) => setUser(e.target.value.trim())} />
          </Field>
          <Field label="Password" htmlFor="acc-pw">
            <Input id="acc-pw" type="password" autoComplete="off" value={pw} autoFocus onChange={(e) => setPw(e.target.value)} />
          </Field>
          {effectiveUser !== "root" && (
            <label className="flex items-start gap-2 text-sm">
              <Checkbox checked={sudo} onCheckedChange={(v) => setSudo(v === true)} className="mt-0.5" />
              <span>Let {effectiveUser || "this user"} use sudo without a password
                <span className="block text-xs text-muted-foreground">localceph needs it to run containers and use disks. Writes /etc/sudoers.d/localceph-{effectiveUser || "user"} on the host.</span>
              </span>
            </label>
          )}
          <DialogFooter>
            <Button type="button" variant="outline" onClick={onClose}>Cancel</Button>
            <Button type="submit" disabled={!pw || !effectiveUser || busy}>
              {busy ? <Loader2 className="size-3.5 animate-spin" /> : <KeyRound className="size-3.5" />}Set up
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  )
}
