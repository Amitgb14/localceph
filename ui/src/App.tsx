import { HeartPulse, Play, ShieldCheck, Square } from "lucide-react"
import { useState } from "react"

import { ClusterProvider, useCluster } from "@/components/cluster/provider"
import { JobSheet } from "@/components/cluster/job-sheet"
import { AppSidebar, Wordmark } from "@/components/shell/app-sidebar"
import { CommandPalette } from "@/components/shell/command-palette"
import { CommandGroup, CommandItem, CommandSeparator } from "@/components/ui/command"
import { SidebarInset, SidebarProvider, SidebarTrigger } from "@/components/ui/sidebar"
import { usePath } from "@/lib/router"
import { ActivityPage } from "@/pages/activity"
import { BenchmarksPage } from "@/pages/benchmarks"
import { DaemonsPage } from "@/pages/daemons"
import { HostsPage } from "@/pages/hosts"
import { LogsPage } from "@/pages/logs"
import { OverviewPage } from "@/pages/overview"
import { SetupPage } from "@/pages/setup"

function Route({ path }: { path: string }) {
  switch (path.split("?")[0]) {
    case "/hosts": return <HostsPage />
    case "/daemons": return <DaemonsPage />
    case "/benchmarks": return <BenchmarksPage />
    case "/logs": return <LogsPage />
    case "/activity": return <ActivityPage />
    case "/setup": return <SetupPage />
    default: return <OverviewPage />
  }
}

export default function App() {
  return <ClusterProvider><Shell /></ClusterProvider>
}

function Shell() {
  const path = usePath()
  const [palette, setPalette] = useState(false)
  const { error, status, run, running } = useCluster()
  const connected = !error || !!(status && error.status !== 0 && error.status !== 401)

  return (
    <SidebarProvider>
      <AppSidebar onSearch={() => setPalette(true)} connected={connected} />
      <SidebarInset className="min-w-0">
        {/* Phones: a slim sticky bar with the menu button and wordmark. */}
        <div className="sticky top-0 z-30 flex h-12 items-center gap-2 border-b bg-background/80 px-3 backdrop-blur md:hidden">
          <SidebarTrigger />
          <span className="text-sm font-semibold tracking-tight"><Wordmark /></span>
        </div>
        <main className="min-w-0 flex-1 px-4 py-6 md:px-10 md:py-10">
          <div className="mx-auto w-full max-w-6xl"><Route path={path} /></div>
        </main>
      </SidebarInset>
      <JobSheet />
      <CommandPalette open={palette} setOpen={setPalette}>
        {(go) => (<>
          <CommandSeparator />
          <CommandGroup heading="Cluster">
            <CommandItem disabled={!!running} onSelect={() => { setPalette(false); void run({ cmd: "check" }) }}><ShieldCheck />Run pre-flight check</CommandItem>
            <CommandItem disabled={!!running} onSelect={() => { setPalette(false); void run({ cmd: "up" }) }}><Play />Start or repair (up)</CommandItem>
            <CommandItem disabled={!!running} onSelect={() => { setPalette(false); void run({ cmd: "wait" }) }}><HeartPulse />Wait for HEALTH_OK</CommandItem>
            <CommandItem disabled={!!running} onSelect={() => { setPalette(false); void run({ cmd: "down" }) }}><Square />Stop cluster (keep data)</CommandItem>
            <CommandItem onSelect={() => go("/activity")}>Show recent commands</CommandItem>
          </CommandGroup>
        </>)}
      </CommandPalette>
    </SidebarProvider>
  )
}
