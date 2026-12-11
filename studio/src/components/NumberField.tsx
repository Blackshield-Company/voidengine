// Number entry with a scrub handle: drag the label horizontally for a
// continuous edit (one merge key per gesture), type a value and press Enter
// for a single edit.
import { useEffect, useRef, useState } from "react";
import { fmtNum } from "../util";

interface Props {
  label: string;
  value: number;
  step?: number; // value change per pixel of scrub
  integer?: boolean;
  onScrubStart?: () => void;
  onScrub: (v: number) => void;
  onScrubEnd: () => void;
  onSet: (v: number) => void;
}

export function NumberField({ label, value, step = 0.05, integer, onScrubStart, onScrub, onScrubEnd, onSet }: Props) {
  const [text, setText] = useState(fmtNum(value));
  const focused = useRef(false);
  const cancelled = useRef(false);
  const drag = useRef<{ x: number; v0: number } | null>(null);

  useEffect(() => {
    if (!focused.current) setText(fmtNum(value));
  }, [value]);

  const commitText = () => {
    const v = Number(text);
    if (Number.isFinite(v) && v !== value) onSet(integer ? Math.trunc(v) : v);
    else setText(fmtNum(value));
  };

  return (
    <label className="num-field">
      <span
        className="scrub"
        title="Drag to change"
        onPointerDown={(e) => {
          if (e.button !== 0) return;
          e.currentTarget.setPointerCapture(e.pointerId);
          drag.current = { x: e.clientX, v0: value };
          onScrubStart?.();
        }}
        onPointerMove={(e) => {
          const d = drag.current;
          if (!d) return;
          const scale = e.shiftKey ? 0.1 : 1;
          let v = d.v0 + (e.clientX - d.x) * step * scale;
          if (integer) v = Math.round(v);
          onScrub(v);
        }}
        onPointerUp={(e) => {
          if (!drag.current) return;
          e.currentTarget.releasePointerCapture(e.pointerId);
          drag.current = null;
          onScrubEnd();
        }}
      >
        {label}
      </span>
      <input
        value={text}
        inputMode="decimal"
        onFocus={() => (focused.current = true)}
        onBlur={() => {
          focused.current = false;
          if (cancelled.current) setText(fmtNum(value));
          else commitText();
          cancelled.current = false;
        }}
        onChange={(e) => setText(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter") (e.target as HTMLInputElement).blur();
          if (e.key === "Escape") {
            cancelled.current = true;
            (e.target as HTMLInputElement).blur();
          }
        }}
      />
    </label>
  );
}
