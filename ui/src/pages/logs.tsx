import { FileText, Loader2, RefreshCw } from "lucide-react"
import { useCallback, useEffect, useRef, useState } from "react"

import { EmptyState } from "@/components/common/empty-state"
import { PageHeader } from "@/components/common/page-header"
import { Note } from "@/components/common/panel"
import { WithCluster } from "@/components/cluster/gates"
import { Button } from "@/components/ui/button"
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select"
import { Switch } from "@/components/ui/switch"
import { api } from "@/lib/api"
import { allDaemons, daemonSort } from "@/lib/ceph"
import { navigate, usePath } from "@/lib/router"
import type { ClusterStatus } from "@/lib/types"

export function LogsPage() {
  return <WithCluster>{(s) => <Logs s={s} />}</WithCluster>
}

function Logs({ s }: { s: ClusterStatus }) {
  const path = usePath()
  const daemon = new URLSearchParams(path.split("?")[1] ?? "").get("daemon") ?? ""
  const [tail, setTail] = useState("300")
  const [follow, setFollow] = useState(false)
  const [text, setText] = useState<string | null>(null)
  const [err, setErr] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const box = useRef<HTMLPreElement>(null)
  const daemons = allDaemons(s).sort(daemonSort)

  const load = useCallback(async () => {
    if (!daemon) return
    setBusy(true)
    try {
      const r = await api<{ text: string }>(`/api/logs?daemon=${encodeURIComponent(daemon)}&tail=${tail}`)
      setText(r.text); setErr(null)
    } catch (e) { setErr((e as Error).message) }
    finally { setBusy(false) }
  }, [daemon, tail])

  useEffect(() => { setText(null); void load() }, [load])
  useEffect(() => {
    if (!follow) return
    const t = setInterval(() => { if (!document.hidden) void load() }, 3000)
    return () => clearInterval(t)
  }, [follow, load])
  useEffect(() => { const el = box.current; if (el) el.scrollTop = el.scrollHeight }, [text])

  return (
    <div className="flex flex-col gap-6">
      <PageHeader title="Logs" description="The last lines a daemon wrote, from whichever host runs it." />
      <div className="flex flex-wrap items-center gap-2">
        <Select value={daemon} onValueChange={(d) => navigate(`/logs?daemon=${encodeURIComponent(d)}`)}>
          <SelectTrigger className="h-8 w-full font-mono text-xs sm:w-64" aria-label="Daemon"><SelectValue placeholder="Choose a daemon" /></SelectTrigger>
          <SelectContent>
            {daemons.map((d) => <SelectItem key={d.name} value={d.name} className="font-mono text-xs">{d.name}{d.host && s.mode === "multi" ? ` · ${d.host}` : ""}</SelectItem>)}
          </SelectContent>
        </Select>
        <Select value={tail} onValueChange={setTail}>
          <SelectTrigger className="h-8 w-32 text-xs" aria-label="Lines"><SelectValue /></SelectTrigger>
          <SelectContent>{["100", "300", "1000", "5000"].map((n) => <SelectItem key={n} value={n} className="text-xs">last {n} lines</SelectItem>)}</SelectContent>
        </Select>
        <Button size="sm" variant="outline" disabled={!daemon || busy} onClick={() => void load()}>
          {busy ? <Loader2 className="size-3.5 animate-spin" /> : <RefreshCw className="size-3.5" />}Refresh
        </Button>
        <label className="ml-auto flex items-center gap-2 text-sm">Follow<Switch checked={follow} onCheckedChange={setFollow} disabled={!daemon} aria-label="Follow: refresh every 3 seconds" /></label>
      </div>
      {!daemon ? <EmptyState icon={FileText} title="No daemon chosen" description="Pick one above, or open a log from the Daemons page." />
        : err ? <Note tone="warn">{err}</Note>
          : (
            <pre ref={box} className="h-[60vh] overflow-auto rounded-lg border bg-muted/20 p-4 font-mono text-xs leading-relaxed whitespace-pre-wrap break-words">
              {text === null ? "Loading…" : text || "The log is empty."}
            </pre>
          )}
    </div>
  )
}
