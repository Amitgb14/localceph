import { Loader2 } from "lucide-react"
import { useState, type ReactNode } from "react"

import { Button } from "@/components/ui/button"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog"
import { Input } from "@/components/ui/input"

/** Confirm a risky action. With `typeToConfirm`, the user types that word first. */
export function ConfirmDialog({ open, onOpenChange, title, description, action, destructive, typeToConfirm, onConfirm, children }: {
  open: boolean; onOpenChange: (o: boolean) => void; title: ReactNode; description: ReactNode; action: string
  destructive?: boolean; typeToConfirm?: string; onConfirm: () => Promise<unknown>; children?: ReactNode
}) {
  const [typed, setTyped] = useState("")
  const [busy, setBusy] = useState(false)
  const ok = !typeToConfirm || typed === typeToConfirm
  const go = async () => {
    setBusy(true)
    try { await onConfirm(); onOpenChange(false); setTyped("") } finally { setBusy(false) }
  }
  return (
    <Dialog open={open} onOpenChange={(o) => { onOpenChange(o); if (!o) setTyped("") }}>
      <DialogContent className="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>{description}</DialogDescription>
        </DialogHeader>
        {children}
        {typeToConfirm && (
          <div className="grid gap-1.5">
            <label htmlFor="confirm-type" className="text-xs text-muted-foreground">Type <span className="font-mono text-foreground">{typeToConfirm}</span> to confirm</label>
            <Input id="confirm-type" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" className="font-mono" />
          </div>
        )}
        <DialogFooter>
          <Button variant="outline" onClick={() => onOpenChange(false)}>Cancel</Button>
          <Button variant={destructive ? "destructive" : "default"} disabled={!ok || busy} onClick={go}>
            {busy && <Loader2 className="size-3.5 animate-spin" />}{action}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  )
}
