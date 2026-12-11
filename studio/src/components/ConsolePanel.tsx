// Console: build / play / edserver / studio output with source and text
// filters. `file(line:col)` references are clickable and open the file.
import { useEffect, useMemo, useRef, useState } from "react";
import type { ConsoleLine } from "../api";
import { FILE_REF } from "../util";

export interface ConsoleEntry extends ConsoleLine {
  n: number;
}

interface Props {
  lines: ConsoleEntry[];
  onClear: () => void;
  onOpen: (file: string, line: number, col: number) => void;
}

const SOURCES: ConsoleLine["source"][] = ["build", "play", "edserver", "studio"];

function Linkified({ text, onOpen }: { text: string; onOpen: Props["onOpen"] }) {
  const parts: React.ReactNode[] = [];
  let last = 0;
  for (const m of text.matchAll(FILE_REF)) {
    const i = m.index ?? 0;
    if (i > last) parts.push(text.slice(last, i));
    const [whole, file, line, col] = m;
    parts.push(
      <a key={i} className="file-ref" onClick={() => onOpen(file, Number(line), Number(col))} title="Open in editor">
        {whole}
      </a>,
    );
    last = i + whole.length;
  }
  if (last < text.length) parts.push(text.slice(last));
  return <>{parts}</>;
}

export function ConsolePanel({ lines, onClear, onOpen }: Props) {
  const [filter, setFilter] = useState("");
  const [hidden, setHidden] = useState<Set<string>>(new Set());
  const [errorsOnly, setErrorsOnly] = useState(false);
  const [follow, setFollow] = useState(true);
  const box = useRef<HTMLDivElement>(null);

  const shown = useMemo(() => {
    const f = filter.toLowerCase();
    return lines.filter(
      (l) =>
        !hidden.has(l.source) &&
        (!errorsOnly || l.stream === "stderr" || /error|fail|panic/i.test(l.text)) &&
        (!f || l.text.toLowerCase().includes(f)),
    );
  }, [lines, filter, hidden, errorsOnly]);

  useEffect(() => {
    if (follow && box.current) box.current.scrollTop = box.current.scrollHeight;
  }, [shown, follow]);

  return (
    <div className="console">
      <div className="panel-tools">
        <input placeholder="filter" value={filter} onChange={(e) => setFilter(e.target.value)} />
        {SOURCES.map((s) => (
          <label key={s} className="check">
            <input
              type="checkbox"
              checked={!hidden.has(s)}
              onChange={() =>
                setHidden((h) => {
                  const n = new Set(h);
                  if (n.has(s)) n.delete(s);
                  else n.add(s);
                  return n;
                })
              }
            />
            {s}
          </label>
        ))}
        <label className="check">
          <input type="checkbox" checked={errorsOnly} onChange={(e) => setErrorsOnly(e.target.checked)} /> errors
        </label>
        <label className="check">
          <input type="checkbox" checked={follow} onChange={(e) => setFollow(e.target.checked)} /> follow
        </label>
        <button onClick={onClear}>Clear</button>
        <span className="muted">
          {shown.length}/{lines.length}
        </span>
      </div>
      <div className="console-lines" ref={box}>
        {shown.map((l) => (
          <div key={l.n} className={`cl ${l.stream} src-${l.source}`}>
            <span className="cl-src">{l.source}</span>
            <Linkified text={l.text} onOpen={onOpen} />
          </div>
        ))}
      </div>
    </div>
  );
}
