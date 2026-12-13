import { KeyRound, Plug, Server } from "lucide-react"
import type { ReactNode } from "react"

import { EmptyState } from "@/components/common/empty-state"
import { Skeleton } from "@/components/ui/skeleton"
import { useCluster } from "@/components/cluster/provider"
import { Button } from "@/components/ui/button"
import { href } from "@/lib/router"
import type { ClusterStatus } from "@/lib/types"

/** Renders children with the cluster's status, or says why there is none. */
export function WithCluster({ children, loadingShape }: { children: (s: ClusterStatus) => ReactNode; loadingShape?: ReactNode }) {
  const { status, error, loading, run, running } = useCluster()
  if (loading && !status) return <>{loadingShape ?? <PageSkeleton />}</>
  if (error && !status) {
    if (error.status === 401) {
      return <EmptyState icon={KeyRound} title="Not signed in"
        description={<>Open the link that <span className="font-mono">localceph.sh ui</span> printed. If the server was restarted, it printed a new one.</>} />
    }
    return <EmptyState icon={Plug} title="The localceph server isn't answering"
      description={<>{error.message} Check that <span className="font-mono">localceph.sh ui</span> still runs on the controller and that your SSH tunnel is open.</>} />
  }
  if (status && !status.cluster) {
    return <EmptyState icon={Server} title="No cluster yet"
      description={<>Choose how many daemons, which disks and which machines on the Setup page, or create one with the current settings (one machine, 1 MON, 1 MGR, 1 OSD unless your config says otherwise).</>}
      action={<div className="flex flex-wrap justify-center gap-2">
        <Button size="sm" asChild><a href={href("/setup")}>Set up a cluster</a></Button>
        <Button size="sm" variant="outline" disabled={!!running} onClick={() => run({ cmd: "up" })}>Create with current settings</Button>
      </div>} />
  }
  if (!status) return null
  return <>{children(status)}</>
}

export function PageSkeleton() {
  return (
    <div className="flex flex-col gap-6">
      <Skeleton className="h-9 w-48" />
      <div className="grid gap-3 sm:grid-cols-2 xl:grid-cols-4">{[0, 1, 2, 3].map((i) => <Skeleton key={i} className="h-28" />)}</div>
      <Skeleton className="h-64" />
    </div>
  )
}
