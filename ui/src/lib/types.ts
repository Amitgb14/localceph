/** Shapes of the API answers (see ui/server.py and `localceph.sh status --json`). */

export interface Daemon { name: string; type: string; state: string; host?: string }

export interface Host {
  name: string; addr: string; reachable: boolean; error?: string
  mon: number; mgr: number; osd: number; rgw: number
  daemons: Daemon[]
}

export interface CephStatus {
  health: { status: string; checks: Record<string, { severity: string; summary: { message: string } }> }
  quorum_names?: string[]
  monmap?: { num_mons?: number; min_mon_release_name?: string }
  osdmap?: { num_osds: number; num_up_osds: number; num_in_osds: number; num_remapped_pgs?: number }
  mgrmap?: { available: boolean; num_standbys: number }
  pgmap?: {
    num_pgs: number; num_pools?: number; num_objects?: number
    pgs_by_state?: { state_name: string; count: number }[]
    bytes_used?: number; bytes_total?: number; bytes_avail?: number
    read_bytes_sec?: number; write_bytes_sec?: number; read_op_per_sec?: number; write_op_per_sec?: number
    degraded_ratio?: number; misplaced_ratio?: number; recovering_bytes_per_sec?: number
  }
}

export interface ClusterStatus {
  cluster: true
  health: string
  mode: "single" | "multi"
  profile: string
  config_file: string
  results_dir: string
  created: string
  version: string
  fsid: string
  image: string
  data_dir: string
  env_file: string
  hosts: Host[]
  daemons: Daemon[]
  pending: { added: string[]; removed: string[]; grown: string[] }
  s3_endpoints: string[]
  s3: { user: string; access_key: string; secret_key: string } | null
  ceph: CephStatus | null
  warnings: string[]
}

export interface NoCluster { cluster: false; message: string }

export type StatusAnswer = ClusterStatus | NoCluster

export type JobState = "running" | "cancelling" | "ok" | "failed" | "cancelled"

export interface Job {
  id: string; title: string; command: string; state: JobState; exit_code: number | null
  started: number; ended: number | null; download: boolean
}

export interface JobOutput extends Job { output: string; next: number; truncated: boolean }

export interface BenchRow {
  batch: string; time: string; label: string; release: string; tool: string; test: string; params: string
  MiB_s: string; IOPS: string; avg_lat_ms: string; p99_lat_ms: string; osds: string; backing: string; pool_size: string; dir: string
}

/** What POST /api/jobs accepts. */
export type JobRequest =
  | { cmd: "up"; ignore_checks?: boolean }
  | { cmd: "down" | "check" | "wait" | "collect" | "purge" }
  | { cmd: "stop" | "kill" | "start" | "restart"; targets: string[]; wait?: boolean; signal?: string }
  | { cmd: "remove-host"; name: string; timeout?: number }
  | { cmd: "ssh-setup"; addr: string; user: string; password: string; sudo?: boolean }
  | { cmd: "add-host"; name: string; addr: string; mon?: number; mgr?: number; osd?: number; rgw?: number; devices?: string; check_only?: boolean; ignore_checks?: boolean }
  | { cmd: "bench"; tool: string; options: Record<string, string>; clients?: string[]; force?: boolean; label?: string }
