import { createContext, useCallback, useContext, useEffect, useRef, useState, type ReactNode } from "react"
import { toast } from "sonner"

import { api, ApiError } from "@/lib/api"
import type { Job, JobRequest, StatusAnswer } from "@/lib/types"

interface Cluster {
  status: StatusAnswer | null
  /** Why the last status call failed (server down, not signed in, ...). */
  error: ApiError | null
  loading: boolean
  refresh: () => Promise<void>
  jobs: Job[]
  running: Job | null
  /** Start a command; the job console opens on it. Resolves to the job, or null when refused. */
  run: (req: JobRequest) => Promise<Job | null>
  openJob: (id: string | null) => void
  openJobId: string | null
}

const Ctx = createContext<Cluster | null>(null)

export function useCluster() {
  const c = useContext(Ctx)
  if (!c) throw new Error("useCluster outside ClusterProvider")
  return c
}

export const jobOutcome = (s: Job["state"]) => (s === "ok" ? "succeeded" : s)

export function ClusterProvider({ children }: { children: ReactNode }) {
  const [status, setStatus] = useState<StatusAnswer | null>(null)
  const [error, setError] = useState<ApiError | null>(null)
  const [loading, setLoading] = useState(true)
  const [jobs, setJobs] = useState<Job[]>([])
  const [openJobId, openJob] = useState<string | null>(null)
  const prevJobs = useRef<Record<string, Job["state"]>>({})

  const refresh = useCallback(async () => {
    try {
      setStatus(await api<StatusAnswer>("/api/status"))
      setError(null)
    } catch (e) {
      setError(e as ApiError)
    } finally {
      setLoading(false)
    }
  }, [])

  const loadJobs = useCallback(async () => {
    try {
      const { jobs } = await api<{ jobs: Job[] }>("/api/jobs")
      // Say when a job ends, wherever the user is.
      for (const j of jobs) {
        const before = prevJobs.current[j.id]
        if (before && (before === "running" || before === "cancelling") && j.state !== before) {
          if (j.state === "ok") toast.success(`${j.title}: done`)
          else if (j.state === "failed") toast.error(`${j.title}: failed (exit ${j.exit_code})`, { action: { label: "Show output", onClick: () => openJob(j.id) } })
          else if (j.state === "cancelled") toast(`${j.title}: cancelled`)
          void refresh()
        }
        prevJobs.current[j.id] = j.state
      }
      setJobs(jobs)
    } catch { /* status reports the connection */ }
  }, [refresh])

  const running = jobs.find((j) => j.state === "running" || j.state === "cancelling") ?? null

  useEffect(() => {
    void refresh(); void loadJobs()
    const a = setInterval(() => { if (!document.hidden) void refresh() }, 5000)
    return () => clearInterval(a)
  }, [refresh, loadJobs])

  useEffect(() => {
    const b = setInterval(() => { if (!document.hidden) void loadJobs() }, running ? 1500 : 5000)
    return () => clearInterval(b)
  }, [loadJobs, running])

  const run = useCallback(async (req: JobRequest) => {
    try {
      const job = await api<Job>("/api/jobs", req)
      prevJobs.current[job.id] = job.state
      toast(`Started: ${job.title}`)
      openJob(job.id)
      void loadJobs()
      return job
    } catch (e) {
      toast.error((e as Error).message)
      return null
    }
  }, [loadJobs])

  return (
    <Ctx.Provider value={{ status, error, loading, refresh, jobs, running, run, openJob, openJobId }}>
      {children}
    </Ctx.Provider>
  )
}
