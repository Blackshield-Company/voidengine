// Small shared helpers for the editor UI.

/**
 * Sends only the latest value while a send is in flight (drags produce more
 * pointer events than IPC round trips). `flush` resolves after the last value
 * has been sent, so a following commit_merge lands after it.
 */
export class Coalescer<T> {
  private pending: { v: T } | null = null;
  private running: Promise<void> | null = null;
  private send: (v: T) => Promise<unknown>;

  constructor(send: (v: T) => Promise<unknown>) {
    this.send = send;
  }

  push(v: T) {
    this.pending = { v };
    if (!this.running) this.running = this.pump();
  }

  async flush() {
    while (this.running) await this.running;
  }

  private async pump() {
    while (this.pending) {
      const { v } = this.pending;
      this.pending = null;
      await this.send(v);
    }
    this.running = null;
  }
}

/** A key chord like "Ctrl+Shift+Z" matched against a keyboard event. */
export function matchChord(chord: string, e: KeyboardEvent): boolean {
  const parts = chord.split("+").map((p) => p.trim().toLowerCase());
  const key = parts[parts.length - 1];
  const want = new Set(parts.slice(0, -1));
  if (want.has("ctrl") !== (e.ctrlKey || e.metaKey)) return false;
  if (want.has("shift") !== e.shiftKey) return false;
  if (want.has("alt") !== e.altKey) return false;
  const k = e.key.toLowerCase();
  return k === key || (key === "del" && k === "delete");
}

export function isTextTarget(t: EventTarget | null): boolean {
  if (!(t instanceof HTMLElement)) return false;
  return t.isContentEditable || t.tagName === "TEXTAREA" || (t.tagName === "INPUT" && (t as HTMLInputElement).type !== "checkbox") || t.tagName === "SELECT";
}

/** Decodes a binary PPM (P6, maxval < 256) into ImageData. */
export function decodePpm(buf: ArrayBuffer): ImageData | null {
  const bytes = new Uint8Array(buf);
  let pos = 0;
  const token = (): string => {
    // skip whitespace and comments
    for (;;) {
      while (pos < bytes.length && /\s/.test(String.fromCharCode(bytes[pos]))) pos++;
      if (bytes[pos] === 35 /* # */) {
        while (pos < bytes.length && bytes[pos] !== 10) pos++;
      } else break;
    }
    let s = "";
    while (pos < bytes.length && !/\s/.test(String.fromCharCode(bytes[pos]))) s += String.fromCharCode(bytes[pos++]);
    return s;
  };
  if (token() !== "P6") return null;
  const w = parseInt(token(), 10);
  const h = parseInt(token(), 10);
  const max = parseInt(token(), 10);
  pos++; // single whitespace before the raster
  if (!(w > 0 && h > 0 && max > 0 && max < 256) || pos + w * h * 3 > bytes.length) return null;
  const img = new ImageData(w, h);
  for (let i = 0, j = pos; i < w * h; i++, j += 3) {
    img.data[i * 4] = (bytes[j] * 255) / max;
    img.data[i * 4 + 1] = (bytes[j + 1] * 255) / max;
    img.data[i * 4 + 2] = (bytes[j + 2] * 255) / max;
    img.data[i * 4 + 3] = 255;
  }
  return img;
}

/** `path/file.odin(12:5)` references in compiler output. */
export const FILE_REF = /((?:[A-Za-z]:)?[\w./\\-]+\.(?:odin|vert|frag|glsl|rs|ts|tsx))\((\d+):(\d+)\)/g;

export function fmtNum(v: number): string {
  if (!Number.isFinite(v)) return "0";
  return String(Math.round(v * 1000) / 1000);
}
