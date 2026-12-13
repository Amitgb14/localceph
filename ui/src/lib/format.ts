/** Shown for a value that is absent. Never show 0 for "unknown". */
export const DASH = "—"

export const pluralize = (n: number, one: string, many = `${one}s`) => `${n} ${n === 1 ? one : many}`

export const human = (s: string) => s.replace(/_/g, " ")

export const usd = (n: number | null | undefined, digits = 2) =>
  n == null ? DASH : "$" + Number(n).toLocaleString(undefined, { minimumFractionDigits: digits, maximumFractionDigits: digits })

/** Unix seconds → "Oct 16, 09:30". */
export const fmtTime = (t: number | null | undefined) =>
  t ? new Date(t * 1000).toLocaleString([], { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" }) : DASH

/** Unix seconds → "5m ago". */
export function ago(t: number | null | undefined) {
  if (!t) return "never"
  const x = Date.now() / 1000 - t
  if (x < 60) return "just now"
  if (x < 3600) return `${Math.round(x / 60)}m ago`
  if (x < 86400) return `${Math.round(x / 3600)}h ago`
  return `${Math.round(x / 86400)}d ago`
}

/** Seconds → "0.4s", "12s", "1m 05s", "1h 02m" (as localceph.sh prints them). */
export function duration(sec: number) {
  if (sec < 10) return `${Math.max(0, sec).toFixed(1)}s`
  const s = Math.round(sec)
  if (s < 60) return `${s}s`
  if (s < 3600) return `${Math.floor(s / 60)}m ${String(s % 60).padStart(2, "0")}s`
  return `${Math.floor(s / 3600)}h ${String(Math.floor((s % 3600) / 60)).padStart(2, "0")}m`
}

/** How long a command ran, or has been running. */
export const took = (j: { started: number; ended: number | null }) => duration((j.ended ?? Date.now() / 1000) - j.started)
