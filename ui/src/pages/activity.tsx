import type { ColumnDef } from "@tanstack/react-table"
import { History } from "lucide-react"

import { PageHeader } from "@/components/common/page-header"
import { StatusBadge } from "@/components/common/status-badge"
import { jobOutcome, useCluster } from "@/components/cluster/provider"
import { ColumnHeader } from "@/components/data-table/column-header"
import { DataTable } from "@/components/data-table/data-table"
import { ago, fmtTime } from "@/lib/format"
import type { Job } from "@/lib/types"

const took = (j: Job) => {
  const s = Math.round((j.ended ?? Date.now() / 1000) - j.started)
  return s < 60 ? `${s}s` : `${Math.floor(s / 60)}m ${s % 60}s`
}

const columns: ColumnDef<Job, unknown>[] = [
  { accessorKey: "title", header: ({ column }) => <ColumnHeader column={column} title="Command" />,
    cell: ({ row }) => <div className="min-w-0"><p className="truncate text-sm font-medium">{row.original.title}</p><p className="max-w-md truncate font-mono text-xs text-muted-foreground">{row.original.command}</p></div> },
  { accessorKey: "state", header: ({ column }) => <ColumnHeader column={column} title="State" />,
    cell: ({ row }) => <StatusBadge outcome={jobOutcome(row.original.state)} exitCode={row.original.exit_code} size="sm" /> },
  { accessorKey: "started", header: ({ column }) => <ColumnHeader column={column} title="Started" />,
    cell: ({ row }) => <span className="text-xs text-muted-foreground" title={fmtTime(row.original.started)}>{ago(row.original.started)}</span> },
  { id: "took", header: "Took", cell: ({ row }) => <span className="font-mono text-xs">{took(row.original)}</span> },
]

export function ActivityPage() {
  const { jobs, openJob } = useCluster()
  return (
    <div className="flex flex-col gap-6">
      <PageHeader title="Activity" description="Commands run from this page since the server started (the last 50). Click one for its output." />
      <DataTable data={jobs} columns={columns} noun="command" onRow={(j) => openJob(j.id)}
        search={(j, q) => `${j.title} ${j.command}`.toLowerCase().includes(q)}
        empty={<span className="inline-flex items-center gap-2"><History className="size-4" />Nothing run from here yet. Commands you start show up here with their output.</span>} />
    </div>
  )
}
