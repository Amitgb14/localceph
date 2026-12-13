import { Boxes, FileText, Gauge, History, LayoutDashboard, Server, SlidersHorizontal, type LucideIcon } from "lucide-react"

/** The screens, grouped. `hint` holds extra words the ⌘K palette matches on. */
export interface NavItem { title: string; path: string; icon: LucideIcon; hint: string }

export const NAV: { label: string; items: NavItem[] }[] = [
  { label: "cluster", items: [
    { title: "Overview", path: "/", icon: LayoutDashboard, hint: "home health status s3 keys" },
    { title: "Hosts", path: "/hosts", icon: Server, hint: "machines add remove node" },
    { title: "Daemons", path: "/daemons", icon: Boxes, hint: "osd mon mgr rgw kill stop start restart failure testing" },
    { title: "Setup", path: "/setup", icon: SlidersHorizontal, hint: "config settings create cluster osd count disks remote hosts profile release network" },
  ] },
  { label: "work", items: [
    { title: "Benchmarks", path: "/benchmarks", icon: Gauge, hint: "bench rados rbd fio s3 warp results performance" },
    { title: "Logs", path: "/logs", icon: FileText, hint: "daemon log output" },
    { title: "Activity", path: "/activity", icon: History, hint: "jobs commands history output" },
  ] },
]

export const isActive = (item: NavItem, path: string) => {
  const p = path.split("?")[0]
  return item.path === "/" ? p === "/" : p === item.path || p.startsWith(item.path + "/")
}
