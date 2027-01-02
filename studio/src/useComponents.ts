// Component schemas and project kinds from the document server (components /
// kinds ops, src/core/editor_components.odin), loaded once per connection.
import { useEffect, useMemo, useState } from "react";
import { ed } from "./api";
import type { ComponentSchema, KindInfo } from "./protocol";
import type { Editor } from "./useEditor";

export interface Schemas {
  components: ComponentSchema[];
  categories: string[];
  kinds: KindInfo[];
  byId: Map<string, ComponentSchema>;
}

export const EMPTY_SCHEMAS: Schemas = { components: [], categories: [], kinds: [], byId: new Map() };

export function useComponents(editor: Editor): Schemas {
  const [data, setData] = useState<{ components: ComponentSchema[]; categories: string[]; kinds: KindInfo[] } | null>(null);
  const supported = editor.connected && editor.ops.includes("components");
  useEffect(() => {
    if (!supported) return;
    let live = true;
    void (async () => {
      try {
        const c = await ed({ op: "components" });
        const k = await ed({ op: "kinds" });
        if (live) setData({ components: c.components, categories: c.categories, kinds: k.kinds });
      } catch {
        if (live) setData(null);
      }
    })();
    return () => {
      live = false;
    };
  }, [supported]);
  return useMemo(() => {
    if (!data) return EMPTY_SCHEMAS;
    return { ...data, byId: new Map(data.components.map((c) => [c.id, c])) };
  }, [data]);
}
