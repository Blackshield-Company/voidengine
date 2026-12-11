// Modal overlays: the command palette (Ctrl+P) and a one-line prompt.
import { useMemo, useState } from "react";

export interface PaletteItem {
  id: string;
  label: string;
  hint?: string; // shortcut or source
  disabled?: boolean;
  run: () => void;
}

export function CommandPalette({ items, onClose }: { items: PaletteItem[]; onClose: () => void }) {
  const [q, setQ] = useState("");
  const [cur, setCur] = useState(0);
  const shown = useMemo(() => {
    const words = q.toLowerCase().split(/\s+/).filter(Boolean);
    return items.filter((i) => words.every((w) => `${i.label} ${i.id}`.toLowerCase().includes(w)));
  }, [items, q]);
  const pick = (i: PaletteItem | undefined) => {
    if (!i || i.disabled) return;
    onClose();
    i.run();
  };
  return (
    <div className="overlay" onMouseDown={onClose}>
      <div className="palette" onMouseDown={(e) => e.stopPropagation()}>
        <input
          autoFocus
          placeholder="Type a command"
          value={q}
          onChange={(e) => {
            setQ(e.target.value);
            setCur(0);
          }}
          onKeyDown={(e) => {
            if (e.key === "Escape") onClose();
            else if (e.key === "ArrowDown") setCur((c) => Math.min(c + 1, shown.length - 1));
            else if (e.key === "ArrowUp") setCur((c) => Math.max(c - 1, 0));
            else if (e.key === "Enter") pick(shown[cur]);
            else return;
            e.preventDefault();
          }}
        />
        <ul>
          {shown.map((i, n) => (
            <li key={i.id} className={`${n === cur ? "cur" : ""} ${i.disabled ? "disabled" : ""}`} onMouseEnter={() => setCur(n)} onClick={() => pick(i)}>
              <span>{i.label}</span>
              <span className="muted">{i.hint}</span>
            </li>
          ))}
          {shown.length === 0 && <li className="disabled">No matching command</li>}
        </ul>
      </div>
    </div>
  );
}

export interface PromptSpec {
  title: string;
  value: string;
  choices?: string[]; // offered as quick picks
  onOk: (value: string) => void;
}

export function Prompt({ spec, onClose }: { spec: PromptSpec; onClose: () => void }) {
  const [v, setV] = useState(spec.value);
  const ok = (value: string) => {
    onClose();
    if (value.trim()) spec.onOk(value.trim());
  };
  return (
    <div className="overlay" onMouseDown={onClose}>
      <div className="palette" onMouseDown={(e) => e.stopPropagation()}>
        <div className="prompt-title">{spec.title}</div>
        <input
          autoFocus
          value={v}
          onChange={(e) => setV(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Escape") onClose();
            if (e.key === "Enter") ok(v);
          }}
        />
        {spec.choices && (
          <ul>
            {spec.choices.map((c) => (
              <li key={c} onClick={() => ok(c)}>
                {c}
              </li>
            ))}
            {spec.choices.length === 0 && <li className="disabled">Nothing found</li>}
          </ul>
        )}
      </div>
    </div>
  );
}
