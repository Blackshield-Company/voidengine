// Menu bar with drop-down menus (click to open, hover to switch).
import { useEffect, useState } from "react";

export type MenuItem = { label: string; shortcut?: string; disabled?: boolean; run: () => void } | "-";
export interface Menu {
  label: string;
  items: MenuItem[];
}

export function MenuBar({ menus, right }: { menus: Menu[]; right?: React.ReactNode }) {
  const [open, setOpen] = useState<string | null>(null);
  useEffect(() => {
    if (!open) return;
    const close = () => setOpen(null);
    window.addEventListener("mousedown", close);
    return () => window.removeEventListener("mousedown", close);
  }, [open]);
  return (
    <nav className="menubar">
      {menus.map((m) => (
        <div key={m.label} className="menu" onMouseDown={(e) => e.stopPropagation()}>
          <button className={open === m.label ? "open" : ""} onClick={() => setOpen(open === m.label ? null : m.label)} onMouseEnter={() => open && setOpen(m.label)}>
            {m.label}
          </button>
          {open === m.label && (
            <ul className="menu-items">
              {m.items.map((it, i) =>
                it === "-" ? (
                  <li key={i} className="sep" />
                ) : (
                  <li
                    key={i}
                    className={it.disabled ? "disabled" : ""}
                    onClick={() => {
                      if (it.disabled) return;
                      setOpen(null);
                      it.run();
                    }}
                  >
                    <span>{it.label}</span>
                    {it.shortcut && <kbd>{it.shortcut}</kbd>}
                  </li>
                ),
              )}
            </ul>
          )}
        </div>
      ))}
      <div className="menubar-right">{right}</div>
    </nav>
  );
}
