import type { CephStatus, ClusterStatus, Daemon } from "@/lib/types"

/** HEALTH_OK → a StatusBadge variant and words. */
export function healthBadge(h: string | undefined): { outcome: string; label: string } {
  switch (h) {
    case "HEALTH_OK": return { outcome: "healthy", label: "Healthy" }
    case "HEALTH_WARN": return { outcome: "warn", label: "Warning" }
    case "HEALTH_ERR": return { outcome: "unhealthy", label: "Error" }
    default: return { outcome: "down", label: "Not running" }
  }
}

/** Daemon container state → badge variant. */
export const daemonOutcome = (s: string) => (s === "running" ? "healthy" : s === "stopped" ? "stopped" : s === "unreachable" ? "down" : "unknown")
export const daemonLabel = (s: string) => (s === "running" ? "Running" : s === "stopped" ? "Stopped" : s === "unreachable" ? "Not answering" : s)

export function bytes(n: number | undefined | null) {
  if (n == null) return null
  const u = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
  let i = 0, x = n
  while (x >= 1024 && i < u.length - 1) { x /= 1024; i++ }
  return { value: x >= 100 || i === 0 ? x.toFixed(0) : x.toFixed(1), unit: u[i] }
}
export const bytesText = (n: number | undefined | null) => { const b = bytes(n); return b ? `${b.value} ${b.unit}` : "—" }

export function pgSummary(c: CephStatus | null) {
  const p = c?.pgmap
  if (!p) return null
  const clean = (p.pgs_by_state ?? []).filter((s) => s.state_name === "active+clean").reduce((a, s) => a + s.count, 0)
  return { total: p.num_pgs, clean, other: (p.pgs_by_state ?? []).filter((s) => s.state_name !== "active+clean") }
}

/** Every daemon, with its host, from either mode. */
export function allDaemons(s: ClusterStatus): Daemon[] {
  return s.hosts.flatMap((h) => h.daemons.map((d) => ({ ...d, host: h.name })))
}

/** Natural order: mon, mgr, osd (by number), rgw. */
export function daemonSort(a: Daemon, b: Daemon) {
  const t = ["mon", "mgr", "osd", "rgw"]
  const ta = t.indexOf(a.type), tb = t.indexOf(b.type)
  if (ta !== tb) return ta - tb
  const na = Number(a.name.split(".")[1]), nb = Number(b.name.split(".")[1])
  if (!Number.isNaN(na) && !Number.isNaN(nb)) return na - nb
  return a.name.localeCompare(b.name)
}

/** "mon · mgr · 4 osd · rgw" */
export function hostRoles(h: { mon: number; mgr: number; osd: number; rgw: number }) {
  const r: string[] = []
  if (h.mon) r.push("mon")
  if (h.mgr) r.push("mgr")
  if (h.osd) r.push(`${h.osd} osd`)
  if (h.rgw) r.push(h.rgw > 1 ? `${h.rgw} rgw` : "rgw")
  return r.join(" · ") || "no daemons"
}
