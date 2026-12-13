import { Download, Loader2, Square } from "lucide-react"
import { useEffect, useRef, useState } from "react"
import { toast } from "sonner"

import { StatusBadge } from "@/components/common/status-badge"
import { jobOutcome, useCluster } from "@/components/cluster/provider"
import { Button } from "@/components/ui/button"
import { Sheet, SheetContent, SheetDescription, SheetHeader, SheetTitle } from "@/components/ui/sheet"
import { api } from "@/lib/api"
import { took } from "@/lib/format"
import type { JobOutput } from "@/lib/types"

/** The output of one command, live while it runs. */
export function JobSheet() {
  const { openJobId, openJob } = useCluster()
  return (
    <Sheet open={!!openJobId} onOpenChange={(o) => !o && openJob(null)}>
      <SheetContent className="flex w-full flex-col gap-0 sm:max-w-3xl">
        {openJobId && <JobView id={openJobId} key={openJobId} />}
      </SheetContent>
    </Sheet>
  )
}

function JobView({ id }: { id: string }) {
  const [job, setJob] = useState<JobOutput | null>(null)
  const [text, setText] = useState("")
  const [err, setErr] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const next = useRef(0)
  const box = useRef<HTMLPreElement>(null)
  const stick = useRef(true)

  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout>
    const tick = async () => {
      try {
        const j = await api<JobOutput>(`/api/jobs/${id}?from=${next.current}`)
        if (!alive) return
        next.current = j.next
        if (j.output) setText((t) => t + j.output)
        setJob(j)
        if (j.state === "running" || j.state === "cancelling") timer = setTimeout(tick, 1000)
      } catch (e) {
        if (alive) setErr((e as Error).message)
      }
    }
    void tick()
    return () => { alive = false; clearTimeout(timer) }
  }, [id])

  useEffect(() => {
    const el = box.current
    if (el && stick.current) el.scrollTop = el.scrollHeight
  }, [text])

  const cancel = async () => {
    setBusy(true)
    try { await api(`/api/jobs/${id}/cancel`, {}); toast("Cancelling: the command cleans up first") }
    catch (e) { toast.error((e as Error).message) }
    finally { setBusy(false) }
  }

  const live = job?.state === "running" || job?.state === "cancelling"
  return (
    <>
      <SheetHeader className="border-b">
        <div className="flex flex-wrap items-center gap-2 pr-8">
          <SheetTitle>{job?.title ?? "Command"}</SheetTitle>
          {job && <StatusBadge outcome={jobOutcome(job.state)} exitCode={job.exit_code} size="sm" />}
          {job && (
            <span className="font-mono text-xs text-muted-foreground tabular-nums" aria-live="off">
              {live ? `running for ${took(job)}` : `took ${took(job)}`}
            </span>
          )}
        </div>
        <SheetDescription className="font-mono text-xs break-all">{job?.command ?? id}</SheetDescription>
        <div className="flex gap-2">
          {live && (
            <Button size="sm" variant="outline" onClick={cancel} disabled={busy || job?.state === "cancelling"}>
              {busy ? <Loader2 className="size-3.5 animate-spin" /> : <Square className="size-3.5" />}Cancel
            </Button>
          )}
          {job?.download && (
            <Button size="sm" variant="outline" asChild>
              <a href={`/api/jobs/${id}/download`}><Download className="size-3.5" />Download bundle</a>
            </Button>
          )}
        </div>
      </SheetHeader>
      <pre ref={box} onScroll={(e) => { const el = e.currentTarget; stick.current = el.scrollHeight - el.scrollTop - el.clientHeight < 40 }}
        className="min-h-0 flex-1 overflow-auto bg-muted/20 p-4 font-mono text-xs leading-relaxed whitespace-pre-wrap break-words">
        {err ? <span className="text-destructive">{err}</span> : text || (live ? "Waiting for output…" : "No output.")}
        {job?.truncated && "\n… output cut at 2 MB"}
      </pre>
    </>
  )
}
